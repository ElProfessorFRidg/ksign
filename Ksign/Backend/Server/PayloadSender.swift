//
//  PayloadSender.swift
//  Ksign
//

import Foundation
import NIOCore
import Vapor

/// Sends the package to iOS, reporting its progress and where the time went:
/// building it from the app's files, or waiting for iOS to take the bytes (it
/// writes and extracts them while it downloads).
enum PayloadSender {
	struct Report: Sendable {
		var bytes = 0
		var seconds = 0.0
		var reading = 0.0

		var summary: String {
			let megabytes = Double(bytes) / 1_000_000
			return String(
				format: "%.0f MB in %.1f s (%.0f MB/s): %.1f s waiting for the package, %.1f s waiting for iOS",
				megabytes, seconds, megabytes / max(seconds, 0.001), reading, max(seconds - reading, 0)
			)
		}
	}

	/// - Parameter completion: called when the end of the package was sent, or
	///   when sending any part of it failed.
	static func response(
		for req: Request,
		package: StoredPackage,
		chunkSize: Int,
		progress: @escaping @Sendable (Double) -> Void,
		completion: @escaping @Sendable (Result<Report, Error>) -> Void
	) -> Response {
		let size = Int(package.size)
		let tag = "\"\(package.tag)\""
		var headers = HTTPHeaders()
		headers.replaceOrAdd(name: .contentType, value: "application/octet-stream")
		headers.replaceOrAdd(name: .eTag, value: tag)
		headers.replaceOrAdd(name: .acceptRanges, value: "bytes")

		// A download that iOS resumes, unless it started with another package.
		var part = 0..<size
		var status = HTTPResponseStatus.ok
		if let range = req.headers.range, range.unit == .bytes, range.ranges.count == 1,
		   [nil, tag].contains(req.headers.first(name: .ifRange)) {
			guard let asked = bounds(of: range.ranges[0], in: size) else {
				headers.replaceOrAdd(name: .contentRange, value: "bytes */\(size)")
				return Response(status: .rangeNotSatisfiable, headers: headers)
			}
			part = asked
			status = .partialContent
			headers.replaceOrAdd(name: .contentRange, value: "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(size)")
		}

		let bytes = part
		return Response(status: status, headers: headers, body: .init(stream: { writer in
			let sender = Sender(req: req, package: package, bytes: bytes, chunkSize: chunkSize, writer: writer, progress: progress)
			sender.start { result in
				if case .success = result, bytes.upperBound < size { return }
				completion(result)
			}
		}, count: part.count, byteBufferAllocator: req.byteBufferAllocator))
	}

	private static func bounds(of range: HTTPHeaders.Range.Value, in size: Int) -> Range<Int>? {
		let start: Int, end: Int
		switch range {
		case .start(let value): (start, end) = (value, size)
		case .tail(let value): (start, end) = (max(size - value, 0), size)
		case .within(let first, let last): (start, end) = (first, last < size ? last + 1 : size)
		}
		return start >= 0 && start < end ? start..<end : nil
	}

	/// The next chunk is built while iOS takes the current one. Used on the
	/// request's event loop only.
	private final class Sender: @unchecked Sendable {
		private let _req: Request
		private let _package: StoredPackage
		private let _bytes: Range<Int>
		private let _chunkSize: Int
		private let _writer: BodyStreamWriter
		private let _meter: Meter
		private var _completion: ((Result<Report, Error>) -> Void)?

		init(
			req: Request, package: StoredPackage, bytes: Range<Int>, chunkSize: Int,
			writer: BodyStreamWriter, progress: @escaping @Sendable (Double) -> Void
		) {
			_req = req
			_package = package
			_bytes = bytes
			_chunkSize = chunkSize
			_writer = writer
			_meter = Meter(start: bytes.lowerBound, total: Int(package.size), progress: progress)
		}

		func start(completion: @escaping (Result<Report, Error>) -> Void) {
			_completion = completion
			_send(_build(from: _bytes.lowerBound), from: _bytes.lowerBound)
		}

		private func _build(from offset: Int) -> EventLoopFuture<ByteBuffer> {
			let count = min(_chunkSize, _bytes.upperBound - offset)
			let package = _package
			let allocator = _req.byteBufferAllocator
			return _req.application.threadPool.runIfActive(eventLoop: _req.eventLoop) {
				var buffer = allocator.buffer(capacity: count)
				try buffer.writeWithUnsafeMutableBytes(minimumWritableBytes: count) { raw in
					try package.read(into: raw.baseAddress!, count: count, at: UInt64(offset))
					return count
				}
				return buffer
			}
		}

		private func _send(_ chunk: EventLoopFuture<ByteBuffer>, from offset: Int) {
			chunk.whenComplete { result in
				guard case .success(let buffer) = result else { return self._finish(result.map { _ in }) }
				self._meter.didRead()
				let count = buffer.readableBytes
				let next = offset + count
				let following = next < self._bytes.upperBound ? self._build(from: next) : nil
				// Done once iOS's side of the connection has room for it.
				self._writer.write(.buffer(buffer)).whenComplete { result in
					if case .success = result { self._meter.didSend(count) }
					guard case .success = result, let following else { return self._finish(result) }
					self._send(following, from: next)
				}
			}
		}

		private func _finish(_ result: Result<Void, Error>) {
			switch result {
			case .success: _writer.write(.end, promise: nil)
			case .failure(let error): _writer.write(.error(error), promise: nil)
			}
			_completion?(result.map { _meter.finish() })
			_completion = nil
		}
	}

	/// Used on the request's event loop only.
	private final class Meter: @unchecked Sendable {
		private let _first: Int
		private let _total: Int
		private let _progress: @Sendable (Double) -> Void
		private let _start = DispatchTime.now()
		private var _lastSend = DispatchTime.now()
		private var _report = Report()
		private var _percent = 0

		init(start: Int, total: Int, progress: @escaping @Sendable (Double) -> Void) {
			_first = start
			_total = total
			_progress = progress
		}

		func didRead() {
			_report.reading += _seconds(since: _lastSend)
		}

		func didSend(_ count: Int) {
			_lastSend = .now()
			_report.bytes += count
			// One update per percent: each one redraws the install screen.
			let sent = _first + _report.bytes
			let percent = sent * 100 / _total
			guard percent > _percent else { return }
			_percent = percent
			_progress(Double(sent) / Double(_total))
		}

		func finish() -> Report {
			_report.seconds = _seconds(since: _start)
			return _report
		}

		private func _seconds(since time: DispatchTime) -> Double {
			Double(DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / 1_000_000_000
		}
	}
}
