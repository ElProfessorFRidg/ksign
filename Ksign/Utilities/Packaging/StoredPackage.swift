//
//  StoredPackage.swift
//  Ksign
//

import Foundation

/// The .ipa of an app that is never written to disk: any part of it is built
/// from the app's files when it is asked for.
///
/// Nothing is compressed, so the place of every byte is known from the list of
/// files. Only the checksums have to be read beforehand, on all cores. Writing
/// the .ipa took as much disk space as the app, and as long as copying it.
final class StoredPackage: @unchecked Sendable {
	let size: UInt64
	/// Changes with any byte of the package.
	let tag: String
	private let _records: [IPAPacker.Record]
	private let _directory: [UInt8]
	private let _directoryOffset: UInt64

	/// - Parameter streamable: writes what iOS needs to extract the package while
	///   it downloads it (see `StreamingZip`). Packages with a file over 4 GB,
	///   which that format cannot describe, are made without it.
	init(_ manifest: IPAPacker.Manifest, streamable: Bool) throws {
		let streamable = streamable && manifest.entries.allSatisfy { $0.size < IPAPacker.zip64Limit }
		var records = try IPAPacker.records(manifest, streamable: streamable)
		try Self._addChecksums(to: &records)
		_records = records
		_directoryOffset = records.last?.end ?? 0
		_directory = IPAPacker.centralDirectory(records, at: _directoryOffset)
		size = _directoryOffset + UInt64(_directory.count)
		// The directory holds the names, sizes and checksums of all the files.
		let checksum = _directory.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
		tag = String(checksum, radix: 16) + "-" + String(size, radix: 16)
	}

	convenience init(app: URL, streamable: Bool) throws {
		try self.init(IPAPacker.scan(app: app), streamable: streamable)
	}

	/// Copies `count` bytes of the package, from `offset`. Can be called from
	/// several threads. Fails if a file was removed or cut in the meantime.
	func read(into target: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws {
		let stop = offset + UInt64(count)
		precondition(stop <= size, "Read past the end of the package")

		/// The part of `source`, which starts at `position`, that is asked for.
		func copy(_ source: [UInt8], at position: UInt64) {
			let from = max(position, offset), to = min(position + UInt64(source.count), stop)
			guard from < to else { return }
			source.withUnsafeBytes {
				(target + Int(from - offset)).copyMemory(from: $0.baseAddress! + Int(from - position), byteCount: Int(to - from))
			}
		}

		// First record that ends after `offset`.
		var low = 0, high = _records.count
		while low < high {
			let middle = (low + high) / 2
			if _records[middle].end > offset { high = middle } else { low = middle + 1 }
		}
		while low < _records.count, _records[low].offset < stop {
			let record = _records[low]
			low += 1
			if record.dataOffset > offset { copy(record.localHeader(), at: record.offset) }
			if let contents = record.contents {
				copy(contents, at: record.dataOffset)
				continue
			}
			let from = max(record.dataOffset, offset), to = min(record.end, stop)
			guard from < to else { continue }
			try IPAPacker.withFile(record.entry.path) { file in
				try IPAPacker.read(file, record.entry.path, into: target + Int(from - offset), count: Int(to - from), at: from - record.dataOffset)
			}
		}
		if stop > _directoryOffset { copy(_directory, at: _directoryOffset) }
	}

	// MARK: Checksums

	private struct Piece {
		let record: Int
		let start: UInt64
		let length: UInt64
	}

	private static func _addChecksums(to records: inout [IPAPacker.Record]) throws {
		// Big files are cut in pieces and small ones grouped: every core gets
		// about the same amount, whatever the app is made of.
		let share: UInt64 = 4 << 20
		var pieces: [Piece] = []
		var groups: [Range<Int>] = []
		var first = 0
		var bytes: UInt64 = 0
		for index in records.indices {
			if let contents = records[index].contents {
				records[index].crc = contents.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
				continue
			}
			let size = records[index].entry.size
			var start: UInt64 = 0
			while start < size {
				let length = min(size - start, share)
				pieces.append(Piece(record: index, start: start, length: length))
				start += length
				bytes += length
				if bytes >= share || pieces.count - first >= 128 {
					groups.append(first..<pieces.count)
					first = pieces.count
					bytes = 0
				}
			}
		}
		if first < pieces.count { groups.append(first..<pieces.count) }

		// Small enough to stay in the core's cache between the two steps.
		let step = 256 << 10
		let buffers = IPAPacker.Buffers(size: step)
		let paths = records.map(\.entry.path)
		var checksums = [UInt32](repeating: 0, count: pieces.count)
		let lock = NSLock()
		try IPAPacker.parallel(groups.count) { index in
			let group = groups[index]
			let found: [UInt32] = try buffers.use { buffer in
				try group.map { number in
					let piece = pieces[number]
					let path = paths[piece.record]
					return try IPAPacker.withFile(path) { file in
						var crc: UInt32 = 0
						var done: UInt64 = 0
						while done < piece.length {
							let count = Int(min(piece.length - done, UInt64(step)))
							try IPAPacker.read(file, path, into: buffer, count: count, at: piece.start + done)
							crc = ks_crc32(crc, buffer, count)
							done += UInt64(count)
						}
						return crc
					}
				}
			}
			lock.lock()
			checksums.replaceSubrange(group, with: found)
			lock.unlock()
		}
		for (piece, crc) in zip(pieces, checksums) {
			records[piece.record].crc = piece.start == 0 ? crc : ks_crc32_combine(records[piece.record].crc, crc, piece.length)
		}
	}
}
