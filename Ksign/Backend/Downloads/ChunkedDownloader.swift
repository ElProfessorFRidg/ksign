//
//  ChunkedDownloader.swift
//  Ksign
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking // Linux, for scripts/DownloadChecks.swift
#endif

// MARK: - Probe
struct ChunkedDownloadProbe {
	/// URL after redirects (CDN), so every chunk hits the final host directly.
	let url: URL
	let totalBytes: Int64
	let etag: String?
	let suggestedFilename: String?
}

enum ChunkedDownloadError: LocalizedError {
	case unexpectedResponse
	case incompleteFile
	
	var errorDescription: String? {
		switch self {
		case .unexpectedResponse: "The server did not honor the range request."
		case .incompleteFile: "The downloaded file is incomplete."
		}
	}
}

// MARK: - ChunkedDownloader
/// Downloads a file as several byte ranges in parallel (like a download manager)
/// and writes them straight into one pre-allocated file.
///
/// - Each of the `maxConnections` lanes has its own URLSession, so each gets
///   its own TCP connection: one session would put every range on a single
///   HTTP/2 connection, which shares one congestion window and gains nothing.
/// - When no range is left to start, a free lane takes over the end of the
///   range that would finish last at its measured speed, so one slow
///   connection does not hold up the end of the download.
/// - Bytes are written with `pwrite` at their offset, region by region, with
///   no copy and no seek.
///
/// All state is only touched from `_queue`, the serial delegate queue.
final class ChunkedDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
	/// Files smaller than this are not worth splitting.
	static let minimumSize: Int64 = 8 * 1024 * 1024
	private static let maxConnections = 8
	private static let maxRetries = 4
	/// An idle lane takes over part of a running range only if it gets at least this much.
	private static let minimumSplit: Int64 = 256 * 1024
	
	private struct Chunk {
		let start: Int64
		var end: Int64 // inclusive; lowered when the range is split
		var received: Int64 = 0
		var attempts = 0
		var nextOffset: Int64 { start + received }
		var remaining: Int64 { end - nextOffset + 1 }
		var isComplete: Bool { nextOffset > end }
	}
	
	private struct Transfer {
		let chunk: Int
		let lane: Int
		let started: Date
		let startOffset: Int64
	}
	
	/// (bytes received, total bytes). Called from the delegate queue.
	var onProgress: ((Int64, Int64) -> Void)?
	/// Called once, from the delegate queue, with the finished file or an error.
	var onCompletion: ((Result<URL, Error>) -> Void)?
	
	let probe: ChunkedDownloadProbe
	let fileURL: URL
	
	private let _queue = OperationQueue()
	private var _lanes: [URLSession] = []
	private var _freeLanes: [Int] = []
	private var _chunks: [Chunk] = []
	private var _pending: [Int] = []
	private var _active: [ObjectIdentifier: Transfer] = [:]
	private var _fd: Int32 = -1
	private var _received: Int64 = 0
	private var _lastReport = Date.distantPast
	private var _finished = false
	
	init(probe: ChunkedDownloadProbe) {
		self.probe = probe
		self.fileURL = FileManager.default.temporaryDirectory
			.appendingPathComponent("FeatherChunks_\(UUID().uuidString).part")
		super.init()
		
		_queue.maxConcurrentOperationCount = 1
		_queue.qualityOfService = .userInitiated
		
		for _ in 0..<Self.maxConnections {
			let configuration = URLSessionConfiguration.default
			configuration.httpMaximumConnectionsPerHost = 1
			configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
			configuration.urlCache = nil
			configuration.timeoutIntervalForRequest = 30
			_lanes.append(URLSession(configuration: configuration, delegate: self, delegateQueue: _queue))
		}
		_freeLanes = Array(_lanes.indices)
	}
	
	// MARK: Probe
	/// Asks the server for the first byte only. Returns nil when ranges are not
	/// supported or the file is too small, the caller then falls back to a normal download.
	static func probe(url: URL) async -> ChunkedDownloadProbe? {
		guard url.scheme == "https" || url.scheme == "http" else { return nil }
		
		let delegate = ProbeDelegate()
		let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
		defer { session.finishTasksAndInvalidate() }
		
		var request = URLRequest(url: url)
		request.timeoutInterval = 15
		request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
		request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
		
		let response: HTTPURLResponse? = await withCheckedContinuation { continuation in
			delegate.set(continuation)
			session.dataTask(with: request).resume()
		}
		
		guard
			let response,
			response.statusCode == 206,
			let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
			let totalString = contentRange.split(separator: "/").last,
			let total = Int64(totalString),
			total >= minimumSize
		else { return nil }
		
		return ChunkedDownloadProbe(
			url: response.url ?? url,
			totalBytes: total,
			etag: response.value(forHTTPHeaderField: "ETag"),
			suggestedFilename: response.suggestedFilename
		)
	}
	
	// MARK: Control
	func start() {
		_queue.addOperation { self._start() }
	}
	
	func cancel() {
		_queue.addOperation {
			guard !self._finished else { return }
			self._finished = true
			self._cleanUp(removeFile: true)
		}
	}
	
	// MARK: Private (delegate queue only)
	private func _start() {
		let total = probe.totalBytes
		let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
		guard fd >= 0 else {
			_complete(.failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
			return
		}
		_fd = fd
		#if canImport(Darwin)
		// Reserve the space now: a full disk fails here, not at 90 %.
		var store = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(total), fst_bytesalloc: 0)
		if fcntl(fd, F_PREALLOCATE, &store) == -1, errno == ENOSPC {
			_complete(.failure(CocoaError(.fileWriteOutOfSpace)))
			return
		}
		#endif
		guard ftruncate(fd, off_t(total)) == 0 else {
			_complete(.failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)))
			return
		}
		
		// Small chunks keep every connection busy until the end, so a slow one never holds everything back.
		let chunkSize = min(8 * 1024 * 1024, max(1024 * 1024, total / 32))
		var offset: Int64 = 0
		while offset < total {
			let end = min(offset + chunkSize - 1, total - 1)
			_chunks.append(Chunk(start: offset, end: end))
			offset = end + 1
		}
		_pending = Array(_chunks.indices)
		_pump()
	}
	
	private func _pump() {
		while !_finished, !_freeLanes.isEmpty {
			if !_pending.isEmpty {
				_startTask(for: _pending.removeFirst())
			} else if let split = _split() {
				_startTask(for: split)
			} else {
				break
			}
		}
	}
	
	/// Bytes per second of a running transfer, once it has run long enough to tell.
	private func _rate(_ transfer: Transfer, now: Date) -> Double? {
		let elapsed = now.timeIntervalSince(transfer.started)
		guard elapsed > 0.25 else { return nil }
		return Double(_chunks[transfer.chunk].nextOffset - transfer.startOffset) / elapsed
	}
	
	/// Moves the end of the running range that would finish last into a new
	/// chunk for an idle lane, sized so both should finish together.
	private func _split() -> Int? {
		let now = Date()
		let transfers = Array(_active.values)
		let rates = transfers.compactMap { _rate($0, now: now) }.sorted()
		let typical = rates.isEmpty ? nil : rates[rates.count / 2]
		
		func timeLeft(_ transfer: Transfer) -> Double {
			let remaining = Double(_chunks[transfer.chunk].remaining)
			guard let speed = _rate(transfer, now: now) ?? typical, speed > 0 else {
				return remaining.isZero ? 0 : .infinity
			}
			return remaining / speed
		}
		guard let slowest = transfers.max(by: { timeLeft($0) < timeLeft($1) }) else { return nil }
		
		let index = slowest.chunk
		let remaining = _chunks[index].remaining
		guard remaining >= 2 * Self.minimumSplit else { return nil }
		// The running lane keeps its share at its own speed; the idle one is
		// expected to go at the typical speed.
		var keep = remaining / 2
		if let speed = _rate(slowest, now: now), let typical, speed + typical > 0 {
			keep = Int64(Double(remaining) * speed / (speed + typical))
		}
		keep = min(max(keep, 0), remaining - Self.minimumSplit)
		
		let middle = _chunks[index].nextOffset + keep
		_chunks.append(Chunk(start: middle, end: _chunks[index].end))
		_chunks[index].end = middle - 1
		return _chunks.count - 1
	}
	
	private func _startTask(for index: Int) {
		let chunk = _chunks[index]
		var request = URLRequest(url: probe.url)
		request.setValue("bytes=\(chunk.nextOffset)-\(chunk.end)", forHTTPHeaderField: "Range")
		request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
		if let etag = probe.etag, !etag.hasPrefix("W/") {
			// If the file changed meanwhile the server answers 200 and we fall back.
			request.setValue(etag, forHTTPHeaderField: "If-Range")
		}
		let lane = _freeLanes.removeLast()
		let task = _lanes[lane].dataTask(with: request)
		_active[ObjectIdentifier(task)] = Transfer(chunk: index, lane: lane, started: Date(), startOffset: chunk.nextOffset)
		task.resume()
	}
	
	private func _report(force: Bool = false) {
		let now = Date()
		guard force || now.timeIntervalSince(_lastReport) > 0.1 else { return }
		_lastReport = now
		onProgress?(_received, probe.totalBytes)
	}
	
	private func _complete(_ result: Result<URL, Error>) {
		guard !_finished else { return }
		_finished = true
		if case .failure = result {
			_cleanUp(removeFile: true)
		} else {
			_cleanUp(removeFile: false)
		}
		onCompletion?(result)
	}
	
	private func _cleanUp(removeFile: Bool) {
		if _fd >= 0 {
			close(_fd)
			_fd = -1
		}
		_lanes.forEach { $0.invalidateAndCancel() }
		if removeFile {
			try? FileManager.default.removeItem(at: fileURL)
		}
	}
	
	private func _checkDone() {
		guard _pending.isEmpty, _active.isEmpty, _chunks.allSatisfy(\.isComplete) else { return }
		_report(force: true)
		var info = stat()
		let ok = fstat(_fd, &info) == 0 && Int64(info.st_size) == probe.totalBytes && fsync(_fd) == 0
		if ok {
			close(_fd)
			_fd = -1
			_complete(.success(fileURL))
		} else {
			_complete(.failure(ChunkedDownloadError.incompleteFile))
		}
	}
	
	/// Writes `data` at `offset`, region by region, without copying it.
	private func _write(_ data: Data, at offset: Int64) -> Bool {
		var position = off_t(offset)
		for region in data.regions {
			let ok = region.withUnsafeBytes { buffer -> Bool in
				var done = 0
				while done < buffer.count {
					let written = pwrite(_fd, buffer.baseAddress! + done, buffer.count - done, position + off_t(done))
					if written < 0 {
						if errno == EINTR { continue }
						return false
					}
					done += written
				}
				return true
			}
			guard ok else { return false }
			position += off_t(region.count)
		}
		return true
	}
	
	// MARK: URLSessionDataDelegate
	func urlSession(
		_ session: URLSession,
		dataTask: URLSessionDataTask,
		didReceive response: URLResponse,
		completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
	) {
		guard
			(response as? HTTPURLResponse)?.statusCode == 206,
			_active[ObjectIdentifier(dataTask)] != nil
		else {
			completionHandler(.cancel)
			_complete(.failure(ChunkedDownloadError.unexpectedResponse))
			return
		}
		completionHandler(.allow)
	}
	
	func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
		guard !_finished, let index = _active[ObjectIdentifier(dataTask)]?.chunk, _fd >= 0 else { return }
		
		// Never write past the end of the range, which may have been split meanwhile.
		let remaining = _chunks[index].remaining
		let data = data.count > remaining ? data.prefix(Int(max(remaining, 0))) : data
		if !data.isEmpty {
			guard _write(data, at: _chunks[index].nextOffset) else {
				let code = errno
				_complete(.failure(code == ENOSPC ? CocoaError(.fileWriteOutOfSpace) : POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))
				return
			}
			_chunks[index].received += Int64(data.count)
			_received += Int64(data.count)
			_report()
		}
		// The rest of this range belongs to another lane now: stop downloading it twice.
		if _chunks[index].isComplete {
			dataTask.cancel()
		}
	}
	
	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard !_finished, let transfer = _active.removeValue(forKey: ObjectIdentifier(task)) else { return }
		_freeLanes.append(transfer.lane)
		let index = transfer.chunk
		
		// Complete, even when we cancelled it after a split.
		if _chunks[index].isComplete {
			_pump()
			_checkDone()
			return
		}
		
		// Network hiccup or short answer: retry only what is missing, with a short backoff.
		_chunks[index].attempts += 1
		guard _chunks[index].attempts <= Self.maxRetries else {
			_complete(.failure(error ?? ChunkedDownloadError.incompleteFile))
			return
		}
		let delay = 0.5 * Double(_chunks[index].attempts)
		DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
			guard let self else { return }
			self._queue.addOperation {
				guard !self._finished else { return }
				self._pending.insert(index, at: 0)
				self._pump()
			}
		}
	}
}

// MARK: - ProbeDelegate
private final class ProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
	private let _lock = NSLock()
	private var _continuation: CheckedContinuation<HTTPURLResponse?, Never>?
	
	func set(_ continuation: CheckedContinuation<HTTPURLResponse?, Never>) {
		_lock.lock(); defer { _lock.unlock() }
		_continuation = continuation
	}
	
	private func _resume(_ response: HTTPURLResponse?) {
		_lock.lock()
		let continuation = _continuation
		_continuation = nil
		_lock.unlock()
		continuation?.resume(returning: response)
	}
	
	// Headers are enough, cancel before any body is downloaded.
	func urlSession(
		_ session: URLSession,
		dataTask: URLSessionDataTask,
		didReceive response: URLResponse,
		completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
	) {
		completionHandler(.cancel)
		_resume(response as? HTTPURLResponse)
	}
	
	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		_resume(nil)
	}
}
