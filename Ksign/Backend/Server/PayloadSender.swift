//
//  PayloadSender.swift
//  Ksign
//

import Foundation
import NIOCore
import Vapor

/// Sends the package to iOS, reporting its progress and where the time went:
/// reading the file here, or waiting for iOS to take the bytes (it writes and
/// extracts them while it downloads).
enum PayloadSender {
	struct Report: Sendable {
		var bytes = 0
		var seconds = 0.0
		var reading = 0.0

		var summary: String {
			let megabytes = Double(bytes) / 1_000_000
			return String(
				format: "%.0f MB in %.1f s (%.0f MB/s): %.1f s reading the package, %.1f s waiting for iOS",
				megabytes, seconds, megabytes / max(seconds, 0.001), reading, max(seconds - reading, 0)
			)
		}
	}

	static func response(
		for req: Request,
		path: String,
		chunkSize: Int,
		progress: @escaping @Sendable (Double) -> Void,
		completion: @escaping @Sendable (Result<Report?, Error>) -> Void
	) -> Response {
		// Vapor writes the headers and answers Range requests (a download iOS
		// resumes); only the body of a full download is replaced.
		let response = req.fileio.streamFile(at: path, chunkSize: chunkSize) { result in
			completion(result.map { nil })
		}
		let size = response.body.count
		guard response.status == .ok, size > 0 else { return response }

		response.body = .init(stream: { writer in
			let meter = Meter(total: size, progress: progress)
			let handle: NIOFileHandle
			do {
				handle = try NIOFileHandle(path: path)
			} catch {
				writer.write(.error(error), promise: nil)
				completion(.failure(error))
				return
			}
			req.application.fileio.readChunked(
				fileHandle: handle,
				byteCount: size,
				chunkSize: chunkSize,
				allocator: req.byteBufferAllocator,
				eventLoop: req.eventLoop
			) { chunk in
				let count = chunk.readableBytes
				meter.didRead()
				// Done once iOS's side of the connection has room for it.
				return writer.write(.buffer(chunk)).map { meter.didSend(count) }
			}.whenComplete { result in
				try? handle.close()
				switch result {
				case .success:
					writer.write(.end, promise: nil)
				case .failure(let error):
					writer.write(.error(error), promise: nil)
				}
				completion(result.map { meter.finish() })
			}
		}, count: size, byteBufferAllocator: req.byteBufferAllocator)
		return response
	}

	/// Used on the request's event loop only.
	private final class Meter: @unchecked Sendable {
		private let _total: Int
		private let _progress: @Sendable (Double) -> Void
		private let _start = DispatchTime.now()
		private var _lastSend = DispatchTime.now()
		private var _report = Report()
		private var _percent = 0

		init(total: Int, progress: @escaping @Sendable (Double) -> Void) {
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
			let percent = _report.bytes * 100 / _total
			guard percent > _percent else { return }
			_percent = percent
			_progress(Double(_report.bytes) / Double(_total))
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
