//
//  FastUnzip.swift
//  Ksign
//

import Foundation

/// Swift side of `ks_unzip` (KSUnzip.c): parallel, memory-mapped ZIP
/// extraction with CRC checks. The default extraction library.
enum FastUnzip {
	/// Value of `Feather.extractionLibrary` that selects it; also used when unset.
	static let library = "Ksign"

	enum Failure: Error, CustomStringConvertible {
		case damaged(String)
		case io(String)
		case cancelled

		var description: String {
			switch self {
			case .damaged(let reason): return "The archive is damaged (\(reason))."
			case .io(let reason): return reason
			case .cancelled: return "Cancelled"
			}
		}
	}

	/// The library the user picked, `library` when they never picked one.
	static var selectedLibrary: String {
		UserDefaults.standard.string(forKey: "Feather.extractionLibrary") ?? library
	}

	/// Extracts `archive` into `destination` (created if needed).
	/// - Returns: false when the archive needs another extractor (encryption,
	///   a compression method other than deflate, names that are not UTF-8);
	///   nothing usable was written then.
	/// - Parameter progress: called at most once per percent, off the main thread.
	static func extract(
		_ archive: URL,
		to destination: URL,
		progress: ((Double) -> Void)? = nil
	) throws -> Bool {
		try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

		let box = progress.map(_ProgressBox.init)
		let context = box.map { Unmanaged.passUnretained($0).toOpaque() }
		let callback: ks_unzip_progress_fn? = box == nil ? nil : { context, fraction in
			guard let context else { return }
			Unmanaged<_ProgressBox>.fromOpaque(context).takeUnretainedValue().report(fraction)
		}

		var message = [CChar](repeating: 0, count: 256)
		let threads = Int32(min(ProcessInfo.processInfo.activeProcessorCount, 8))
		let result = withExtendedLifetime(box) {
			ks_unzip(archive.path, destination.path, threads, callback, context, nil, &message, message.count)
		}
		let reason = String(cString: message)

		switch result {
		case Int32(KS_UNZIP_OK):
			return true
		case Int32(KS_UNZIP_UNSUPPORTED):
			print("[FastUnzip] \(archive.lastPathComponent): \(reason), using another extractor")
			return false
		case Int32(KS_UNZIP_CORRUPT):
			throw Failure.damaged(reason)
		case Int32(KS_UNZIP_CANCELLED):
			throw Failure.cancelled
		default:
			if reason.contains("No space left") {
				throw CocoaError(.fileWriteOutOfSpace)
			}
			throw Failure.io(reason)
		}
	}
}

/// Carries the Swift progress closure through the C callback's context pointer.
private final class _ProgressBox {
	let report: (Double) -> Void
	init(_ report: @escaping (Double) -> Void) { self.report = report }
}
