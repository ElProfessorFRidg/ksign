//
//  IPAPacker.swift
//  Ksign
//

import Foundation

/// Writes an IPA (a ZIP with `Payload/<App>.app/...`) straight from the app
/// folder, without copying it first.
///
/// Stored entries have sizes known up front, so the place of every byte of the
/// archive is known before writing: all cores fill and checksum their own 4 MB
/// of it at the same time. Compressed ones are deflated on all cores, 1 MB each,
/// and written in order. ZIP64 records are added only when the archive needs
/// them (over 4 GB or 65,535 entries).
enum IPAPacker {
	struct Entry {
		/// Path inside the archive; directories end with "/".
		let name: String
		/// Absolute path on disk.
		let path: String
		let mode: mode_t
		let size: UInt64
		let modified: time_t

		var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
		var isSymlink: Bool { mode & S_IFMT == S_IFLNK }
	}

	/// Everything in the app, read once: used both to pack and to tell whether
	/// a packaged copy is still current.
	struct Manifest {
		let entries: [Entry]
		let totalBytes: UInt64

		/// Changes when any file is added, removed, resized or modified.
		var fingerprint: String {
			var hasher = FNV1a()
			for entry in entries {
				hasher.combine(entry.name)
				hasher.combine(UInt64(entry.size))
				hasher.combine(UInt64(bitPattern: Int64(entry.modified)))
				hasher.combine(UInt64(entry.mode))
			}
			return String(hasher.value, radix: 16)
		}
	}

	enum PackError: Error, LocalizedError {
		case unreadable(String, Int32)
		case writeFailed(Int32)

		var errorDescription: String? {
			switch self {
			case .unreadable(let path, let code):
				return "Cannot read \((path as NSString).lastPathComponent): \(String(cString: strerror(code)))"
			case .writeFailed(let code):
				return "Cannot write the package: \(String(cString: strerror(code)))"
			}
		}
	}

	// MARK: Scan

	/// Lists `app` as `Payload/<app name>/...`, depth first, without following symlinks.
	static func scan(app: URL) throws -> Manifest {
		var entries: [Entry] = []
		var total: UInt64 = 0

		func add(_ path: String, name: String) throws {
			var info = stat()
			guard lstat(path, &info) == 0 else { throw PackError.unreadable(path, errno) }
			let isDirectory = info.st_mode & S_IFMT == S_IFDIR
			let size = isDirectory ? 0 : UInt64(info.st_size)
			entries.append(Entry(
				name: isDirectory ? name + "/" : name,
				path: path,
				mode: info.st_mode,
				size: size,
				modified: IPAPacker.modificationTime(info)
			))
			total += size
			guard isDirectory else { return }

			guard let directory = opendir(path) else { throw PackError.unreadable(path, errno) }
			var children: [String] = []
			while let item = readdir(directory) {
				let child = withUnsafeBytes(of: item.pointee.d_name) { raw in
					String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
				}
				if child != "." && child != ".." { children.append(child) }
			}
			closedir(directory)
			// Stable order, so the same app always gives the same archive.
			children.sort()
			for child in children {
				try add(path + "/" + child, name: name + "/" + child)
			}
		}

		let root = app.standardizedFileURL.path
		var rootInfo = stat()
		guard lstat(root, &rootInfo) == 0 else { throw PackError.unreadable(root, errno) }
		entries.append(Entry(name: "Payload/", path: root, mode: S_IFDIR | 0o755, size: 0, modified: modificationTime(rootInfo)))
		try add(root, name: "Payload/" + app.lastPathComponent)
		return Manifest(entries: entries, totalBytes: total)
	}

	// MARK: Pack

	/// - Parameters:
	///   - streamable: writes what iOS needs to extract the package while it
	///     downloads it (see `StreamingZip`). Packages with a file over 4 GB,
	///     which that format cannot describe, are written without it.
	///   - level: 0 stores the files, 1 (fast) to 9 (small) compresses them. A
	///     streamable package is always stored.
	///   - progress: called from any thread, never twice at once, only upwards.
	static func pack(
		_ manifest: Manifest,
		to output: URL,
		streamable: Bool = false,
		level: Int = 0,
		progress: ((Double) -> Void)? = nil
	) throws {
		let streamable = streamable && manifest.entries.allSatisfy { $0.size < zip64Limit }
		let meter = Meter(total: manifest.totalBytes, progress: progress)
		let writer = try Writer(path: output.path)
		do {
			if level > 0 && !streamable {
				try writer.writeCompressed(manifest.entries, level: min(level, 9), meter: meter)
			} else {
				try writer.writeStored(try records(manifest, streamable: streamable), meter: meter)
			}
		} catch {
			writer.close()
			unlink(output.path)
			throw error
		}
		writer.close()
		progress?(1)
	}

	/// The entries in the order of the archive, each with its place in it.
	private static func records(_ manifest: Manifest, streamable: Bool) throws -> [Record] {
		var records: [Record] = []
		records.reserveCapacity(manifest.entries.count + 2)
		var offset: UInt64 = 0
		func add(_ entry: Entry, contents: [UInt8]? = nil) throws {
			let record = Record(
				entry: entry,
				contents: try contents ?? linkTarget(entry),
				modeField: streamable ? StreamingZip.modeField(for: entry.mode) : [],
				offset: offset
			)
			records.append(record)
			offset = record.end
		}
		if streamable {
			let modified = manifest.entries.first?.modified ?? 0
			let metadata = try StreamingZip.metadata(for: manifest)
			try add(Entry(name: StreamingZip.folder, path: "", mode: StreamingZip.directoryMode, size: 0, modified: modified))
			try add(
				Entry(name: StreamingZip.metadataName, path: "", mode: StreamingZip.fileMode, size: UInt64(metadata.count), modified: modified),
				contents: metadata
			)
		}
		for entry in manifest.entries { try add(entry) }
		return records
	}

	/// A symlink is stored as its target, with the link mode in the attributes.
	private static func linkTarget(_ entry: Entry) throws -> [UInt8]? {
		guard entry.isSymlink else { return nil }
		var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
		let length = target.withUnsafeMutableBytes { raw in
			readlink(entry.path, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
		}
		guard length >= 0 else { throw PackError.unreadable(entry.path, errno) }
		guard UInt64(length) == entry.size else { throw PackError.unreadable(entry.path, EIO) }
		return Array(target[0..<length])
	}

	// MARK: Streaming

	/// Apple's streamable ZIP, the layout of App Store packages. iOS extracts an
	/// .ipa while it downloads it only if it starts with this metadata record.
	/// Without it, iOS writes the whole .ipa to disk, then reads it again to
	/// extract it: every byte is written twice.
	enum StreamingZip {
		static let folder = "META-INF/"
		static let metadataName = "META-INF/com.apple.ZipMetadata.plist"
		static let directoryMode: mode_t = S_IFDIR | 0o755
		static let fileMode: mode_t = S_IFREG | 0o644

		static func metadata(for manifest: Manifest) throws -> [UInt8] {
			let values: [String: Any] = [
				"Version": 2,
				// Without META-INF and this file, as in Apple's own archives. iOS
				// ends the extraction by this count: it has to be exact.
				"RecordCount": manifest.entries.count,
				"TotalUncompressedBytes": manifest.totalBytes,
				// Signed 16-bit values, as in Apple's own packages.
				"StandardDirectoryPerms": Int(Int16(truncatingIfNeeded: directoryMode)),
				"StandardFilePerms": Int(Int16(truncatingIfNeeded: fileMode)),
			]
			return Array(try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0))
		}

		/// Local headers have no room for the mode, and the central directory
		/// comes too late: entries with another mode than the standard ones
		/// (executables, symlinks) carry it in an extra field.
		static func modeField(for mode: mode_t) -> [UInt8] {
			let isDirectory = mode & S_IFMT == S_IFDIR
			guard mode != (isDirectory ? directoryMode : fileMode) else { return [] }
			var field = ByteWriter()
			field.bytes(Array("SZ".utf8))
			field.u16(2)
			field.u16(UInt16(truncatingIfNeeded: mode))
			return field.data
		}
	}

	// MARK: Writer

	/// One entry of the archive.
	struct Record {
		let entry: Entry
		let name: [UInt8]
		/// Written instead of the file at `entry.path`.
		let contents: [UInt8]?
		let modeField: [UInt8]
		/// Where its local header starts.
		var offset: UInt64
		var isDeflated = false
		var crc: UInt32 = 0
		/// Bytes of its data in the archive.
		var packedSize: UInt64

		init(entry: Entry, contents: [UInt8]?, modeField: [UInt8], offset: UInt64) {
			self.entry = entry
			self.name = Array(entry.name.utf8)
			self.contents = contents
			self.modeField = modeField
			self.offset = offset
			self.packedSize = entry.size
		}

		/// Incompressible data grows a little when deflated.
		var needsZip64: Bool {
			(isDeflated ? entry.size + entry.size / 500 + 4096 : entry.size) >= IPAPacker.zip64Limit
		}
		var headerSize: Int { 30 + name.count + (needsZip64 ? 20 : 0) + modeField.count }
		var dataOffset: UInt64 { offset + UInt64(headerSize) }
		var end: UInt64 { dataOffset + packedSize }
		var flags: UInt16 { name.contains { $0 >= 0x80 } ? 0x0800 : 0 }

		func localHeader() -> [UInt8] {
			let (dosTime, dosDate) = IPAPacker.dosDateTime(entry.modified)
			var header = ByteWriter()
			header.u32(0x0403_4B50)
			header.u16(needsZip64 ? 45 : 20)
			header.u16(flags)
			header.u16(isDeflated ? 8 : 0)
			header.u16(dosTime)
			header.u16(dosDate)
			header.u32(crc)
			header.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(packedSize))
			header.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(entry.size))
			header.u16(UInt16(name.count))
			header.u16((needsZip64 ? 20 : 0) + UInt16(modeField.count))
			header.bytes(name)
			if needsZip64 {
				header.u16(0x0001)
				header.u16(16)
				header.u64(entry.size)
				header.u64(packedSize)
			}
			header.bytes(modeField)
			return header.data
		}
	}

	/// Bytes of the archive, or of a file to compress, that one core takes.
	private static let regionSize = 4 << 20
	private static let partSize = 1 << 20
	private static let historySize = 32 << 10
	/// Sizes and offsets from this value on are written as ZIP64. Lowered by the tests.
	static var zip64Limit: UInt64 = 0xFFFF_FFFF

	private final class Meter: @unchecked Sendable {
		private let _lock = NSLock()
		private let _total: UInt64
		private let _progress: ((Double) -> Void)?
		private var _done: UInt64 = 0

		init(total: UInt64, progress: ((Double) -> Void)?) {
			_total = max(total, 1)
			_progress = progress
		}

		func add(_ bytes: UInt64) {
			guard let _progress else { return }
			_lock.lock(); defer { _lock.unlock() }
			_done += bytes
			_progress(min(Double(_done) / Double(_total), 1))
		}
	}

	/// Runs `count` jobs on all cores. The first error stops the others.
	private static func parallel(_ count: Int, _ job: (Int) throws -> Void) throws {
		let lock = NSLock()
		var failure: Error?
		DispatchQueue.concurrentPerform(iterations: count) { index in
			lock.lock()
			let stopped = failure != nil
			lock.unlock()
			guard !stopped else { return }
			do {
				try job(index)
			} catch {
				lock.lock(); defer { lock.unlock() }
				if failure == nil { failure = error }
			}
		}
		if let failure { throw failure }
	}

	/// Buffers handed from one job to the next, one per core at most.
	private final class Buffers: @unchecked Sendable {
		private let _lock = NSLock()
		private let _size: Int
		private var _free: [UnsafeMutableRawPointer] = []

		init(size: Int) { _size = size }
		deinit { _free.forEach { $0.deallocate() } }

		func use<T>(_ body: (UnsafeMutableRawPointer) throws -> T) rethrows -> T {
			_lock.lock()
			let kept = _free.popLast()
			_lock.unlock()
			let buffer = kept ?? .allocate(byteCount: _size, alignment: 16384)
			defer {
				_lock.lock()
				_free.append(buffer)
				_lock.unlock()
			}
			return try body(buffer)
		}
	}

	/// Reads exactly `count` bytes of a file at `offset`.
	private static func read(_ fd: Int32, _ path: String, into buffer: UnsafeMutableRawPointer, count: Int, at offset: UInt64) throws {
		var done = 0
		while done < count {
			let got = pread(fd, buffer + done, count - done, off_t(offset) + off_t(done))
			if got < 0 {
				if errno == EINTR { continue }
				throw PackError.unreadable(path, errno)
			}
			// The file shrank while packing: the size in the header would be wrong.
			guard got > 0 else { throw PackError.unreadable(path, EIO) }
			done += got
		}
	}

	private final class Writer: @unchecked Sendable {
		private let fd: Int32
		private var isClosed = false

		init(path: String) throws {
			fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
			guard fd >= 0 else { throw PackError.writeFailed(errno) }
		}

		deinit { close() }

		func close() {
			guard !isClosed else { return }
			isClosed = true
			Darwin_close(fd)
		}

		private func write(_ bytes: UnsafeRawPointer, _ count: Int, at offset: UInt64) throws {
			var done = 0
			while done < count {
				let written = pwrite(fd, bytes + done, count - done, off_t(offset) + off_t(done))
				if written < 0 {
					if errno == EINTR { continue }
					throw PackError.writeFailed(errno)
				}
				done += written
			}
		}

		private func write(_ bytes: [UInt8], at offset: UInt64) throws {
			try bytes.withUnsafeBytes { raw in
				guard let base = raw.baseAddress else { return }
				try write(base, raw.count, at: offset)
			}
		}

		// MARK: Stored

		/// Checksum of the part of a file that is in one region. The checksum of
		/// the file is known once all its parts are read.
		private struct PartialCRC {
			let record: Int
			let start: UInt64
			let length: UInt64
			let crc: UInt32
		}

		func writeStored(_ planned: [Record], meter: Meter) throws {
			var records = planned
			let end = records.last?.end ?? 0
			// Room for everything first: a full disk fails now, and the regions
			// do not land in pieces all over the disk.
			#if canImport(Darwin)
			var store = fstore_t(
				fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
				fst_offset: 0, fst_length: off_t(end), fst_bytesalloc: 0
			)
			if end > 0, fcntl(fd, F_PREALLOCATE, &store) != 0, errno == ENOSPC { throw PackError.writeFailed(ENOSPC) }
			#endif
			guard ftruncate(fd, off_t(end)) == 0 else { throw PackError.writeFailed(errno) }

			let region = UInt64(IPAPacker.regionSize)
			let regions = Int((end + region - 1) / region)
			let buffers = Buffers(size: IPAPacker.regionSize)
			let lock = NSLock()
			var partials: [PartialCRC] = []
			var checksums = [UInt32](repeating: 0, count: records.count)

			try IPAPacker.parallel(regions) { index in
				let start = UInt64(index) * region
				let stop = min(start + region, end)
				var found: [PartialCRC] = []
				var whole: [(Int, UInt32)] = []
				var read: UInt64 = 0
				try buffers.use { buffer in
					// First record that ends after the start of the region.
					var low = 0, high = planned.count
					while low < high {
						let middle = (low + high) / 2
						if planned[middle].end > start { high = middle } else { low = middle + 1 }
					}
					var position = low
					while position < planned.count, planned[position].offset < stop {
						defer { position += 1 }
						var record = planned[position]
						let dataStart = max(record.dataOffset, start)
						let dataStop = min(record.end, stop)
						if dataStart < dataStop {
							let target = buffer + Int(dataStart - start)
							let length = Int(dataStop - dataStart)
							let from = dataStart - record.dataOffset
							if let contents = record.contents {
								contents.withUnsafeBytes { target.copyMemory(from: $0.baseAddress! + Int(from), byteCount: length) }
							} else {
								let input = open(record.entry.path, O_RDONLY | O_CLOEXEC)
								guard input >= 0 else { throw PackError.unreadable(record.entry.path, errno) }
								defer { Darwin_close(input) }
								try IPAPacker.read(input, record.entry.path, into: target, count: length, at: from)
								read += UInt64(length)
							}
							let crc = ks_crc32(0, target, length)
							if UInt64(length) == record.packedSize, record.offset >= start {
								record.crc = crc
								whole.append((position, crc))
							} else {
								found.append(PartialCRC(record: position, start: from, length: UInt64(length), crc: crc))
							}
						}
						// The header, or the part of it that is in this region.
						let headerStart = max(record.offset, start)
						let headerStop = min(record.dataOffset, stop)
						if headerStart < headerStop {
							record.localHeader().withUnsafeBytes {
								(buffer + Int(headerStart - start)).copyMemory(
									from: $0.baseAddress! + Int(headerStart - record.offset),
									byteCount: Int(headerStop - headerStart)
								)
							}
						}
					}
					try write(buffer, Int(stop - start), at: start)
				}
				lock.lock()
				partials += found
				for (record, crc) in whole { checksums[record] = crc }
				lock.unlock()
				meter.add(read)
			}

			for index in records.indices { records[index].crc = checksums[index] }
			partials.sort { ($0.record, $0.start) < ($1.record, $1.start) }
			var next = 0
			while next < partials.count {
				let record = partials[next].record
				var crc = partials[next].crc
				next += 1
				while next < partials.count, partials[next].record == record {
					crc = ks_crc32_combine(crc, partials[next].crc, partials[next].length)
					next += 1
				}
				records[record].crc = crc
				try write(ByteWriter.le32(crc), at: records[record].offset + 14)
			}
			try write(IPAPacker.centralDirectory(records, at: end), at: end)
		}

		// MARK: Compressed

		private struct Part {
			let record: Int
			let start: UInt64
			let length: Int
			let isLast: Bool
		}

		func writeCompressed(_ entries: [Entry], level: Int, meter: Meter) throws {
			var records: [Record] = []
			var parts: [Part] = []
			for entry in entries {
				var record = Record(entry: entry, contents: try IPAPacker.linkTarget(entry), modeField: [], offset: 0)
				if let contents = record.contents {
					record.crc = contents.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
				}
				record.isDeflated = record.contents == nil && !entry.isDirectory && entry.size > 0
				if record.isDeflated {
					record.packedSize = 0
					var start: UInt64 = 0
					while start < entry.size {
						let length = min(entry.size - start, UInt64(IPAPacker.partSize))
						parts.append(Part(record: records.count, start: start, length: Int(length), isLast: start + length == entry.size))
						start += length
					}
				}
				records.append(record)
			}

			// A few parts per core at a time: each batch is written in order
			// before the next one, so memory stays bounded.
			let batch = max(ProcessInfo.processInfo.activeProcessorCount, 1) * 4
			let capacity = ks_deflate_bound(IPAPacker.partSize)
			let inputs = Buffers(size: IPAPacker.historySize + IPAPacker.partSize)
			let output = UnsafeMutableRawPointer.allocate(byteCount: capacity * batch, alignment: 16384)
			defer { output.deallocate() }

			var offset: UInt64 = 0
			var nextRecord = 0
			/// Places the entries that come before `record`: they are complete.
			func place(upTo record: Int) throws {
				while nextRecord < record {
					records[nextRecord].offset = offset
					offset = records[nextRecord].end
					try write(records[nextRecord].localHeader(), at: records[nextRecord].offset)
					if let contents = records[nextRecord].contents {
						try write(contents, at: records[nextRecord].dataOffset)
					}
					nextRecord += 1
				}
			}

			var first = 0
			while first < parts.count {
				let count = min(batch, parts.count - first)
				var results = [(size: Int, crc: UInt32)](repeating: (0, 0), count: count)
				let lock = NSLock()
				let paths = records.map(\.entry.path)
				try IPAPacker.parallel(count) { index in
					let part = parts[first + index]
					let path = paths[part.record]
					let history = Int(min(part.start, UInt64(IPAPacker.historySize)))
					let result: (Int, UInt32) = try inputs.use { buffer in
						let input = open(path, O_RDONLY | O_CLOEXEC)
						guard input >= 0 else { throw PackError.unreadable(path, errno) }
						defer { Darwin_close(input) }
						try IPAPacker.read(input, path, into: buffer, count: history + part.length, at: part.start - UInt64(history))
						let size = ks_deflate_part(
							buffer + history, part.length, history, part.isLast, Int32(level),
							output + index * capacity, capacity
						)
						guard size > 0 else { throw PackError.writeFailed(ENOMEM) }
						return (size, ks_crc32(0, buffer + history, part.length))
					}
					lock.lock()
					results[index] = result
					lock.unlock()
					meter.add(UInt64(part.length))
				}
				for index in 0..<count {
					let part = parts[first + index]
					try place(upTo: part.record)
					records[part.record].offset = offset
					let position = records[part.record].end
					try write(output + index * capacity, results[index].size, at: position)
					records[part.record].packedSize += UInt64(results[index].size)
					records[part.record].crc = ks_crc32_combine(records[part.record].crc, results[index].crc, UInt64(part.length))
				}
				first += count
			}
			try place(upTo: records.count)
			try write(IPAPacker.centralDirectory(records, at: offset), at: offset)
		}
	}

	/// The central directory and the end records, written at `start`.
	private static func centralDirectory(_ records: [Record], at start: UInt64) -> [UInt8] {
		var out = ByteWriter()
		out.data.reserveCapacity(records.reduce(100) { $0 + 80 + $1.name.count })
		for record in records {
			let sizeOverflow = record.needsZip64
			let offsetOverflow = record.offset >= zip64Limit
			let zip64 = sizeOverflow || offsetOverflow
			var extra = ByteWriter()
			if zip64 {
				var fields = ByteWriter()
				if sizeOverflow {
					fields.u64(record.entry.size)
					fields.u64(record.packedSize)
				}
				if offsetOverflow { fields.u64(record.offset) }
				extra.u16(0x0001)
				extra.u16(UInt16(fields.data.count))
				extra.bytes(fields.data)
			}

			let (dosTime, dosDate) = dosDateTime(record.entry.modified)
			let type: UInt32 = record.entry.isDirectory ? 0x10 : 0
			out.u32(0x0201_4B50)
			out.u16((3 << 8) | (zip64 ? 45 : 20)) // made by UNIX: keeps permissions
			out.u16(zip64 ? 45 : 20)
			out.u16(record.flags)
			out.u16(record.isDeflated ? 8 : 0)
			out.u16(dosTime)
			out.u16(dosDate)
			out.u32(record.crc)
			out.u32(sizeOverflow ? 0xFFFF_FFFF : UInt32(record.packedSize))
			out.u32(sizeOverflow ? 0xFFFF_FFFF : UInt32(record.entry.size))
			out.u16(UInt16(record.name.count))
			out.u16(UInt16(extra.data.count))
			out.u16(0) // comment
			out.u16(0) // disk
			out.u16(0) // internal attributes
			out.u32((UInt32(record.entry.mode) << 16) | type)
			out.u32(offsetOverflow ? 0xFFFF_FFFF : UInt32(record.offset))
			out.bytes(record.name)
			out.bytes(extra.data)
		}
		let centralSize = UInt64(out.data.count)
		let entryCount = UInt64(records.count)
		let needsZip64 = entryCount >= 0xFFFF || start >= zip64Limit || centralSize >= zip64Limit

		if needsZip64 {
			out.u32(0x0606_4B50)
			out.u64(44)
			out.u16((3 << 8) | 45)
			out.u16(45)
			out.u32(0)
			out.u32(0)
			out.u64(entryCount)
			out.u64(entryCount)
			out.u64(centralSize)
			out.u64(start)
			// Locator
			out.u32(0x0706_4B50)
			out.u32(0)
			out.u64(start + centralSize)
			out.u32(1)
		}
		out.u32(0x0605_4B50)
		out.u16(0)
		out.u16(0)
		out.u16(needsZip64 ? 0xFFFF : UInt16(entryCount))
		out.u16(needsZip64 ? 0xFFFF : UInt16(entryCount))
		out.u32(centralSize >= zip64Limit ? 0xFFFF_FFFF : UInt32(centralSize))
		out.u32(start >= zip64Limit ? 0xFFFF_FFFF : UInt32(start))
		out.u16(0)
		return out.data
	}

	// MARK: Helpers

	static func modificationTime(_ info: stat) -> time_t {
		#if canImport(Darwin)
		return info.st_mtimespec.tv_sec
		#else
		return info.st_mtim.tv_sec
		#endif
	}

	static func dosDateTime(_ time: time_t) -> (time: UInt16, date: UInt16) {
		var seconds = time
		var parts = tm()
		guard localtime_r(&seconds, &parts) != nil, parts.tm_year >= 80 else {
			return (0, (0 << 9) | (1 << 5) | 1) // 1980-01-01
		}
		let dosTime = UInt16(parts.tm_hour << 11 | parts.tm_min << 5 | parts.tm_sec / 2)
		let dosDate = UInt16((parts.tm_year - 80) << 9 | (parts.tm_mon + 1) << 5 | parts.tm_mday)
		return (dosTime, dosDate)
	}

	struct ByteWriter {
		var data: [UInt8] = []

		mutating func u16(_ value: UInt16) {
			data.append(UInt8(value & 0xFF))
			data.append(UInt8(value >> 8))
		}

		mutating func u32(_ value: UInt32) {
			data.append(contentsOf: Self.le32(value))
		}

		mutating func u64(_ value: UInt64) {
			for shift in stride(from: 0, to: 64, by: 8) {
				data.append(UInt8((value >> UInt64(shift)) & 0xFF))
			}
		}

		mutating func bytes(_ bytes: [UInt8]) {
			data.append(contentsOf: bytes)
		}

		static func le32(_ value: UInt32) -> [UInt8] {
			[UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
		}
	}

	struct FNV1a {
		private(set) var value: UInt64 = 0xCBF2_9CE4_8422_2325

		mutating func combine(_ string: String) {
			for byte in string.utf8 { mix(byte) }
			mix(0)
		}

		mutating func combine(_ number: UInt64) {
			for shift in stride(from: 0, to: 64, by: 8) {
				mix(UInt8((number >> UInt64(shift)) & 0xFF))
			}
		}

		private mutating func mix(_ byte: UInt8) {
			value ^= UInt64(byte)
			value = value &* 0x0000_0100_0000_01B3
		}
	}
}

// `close` is shadowed by `Writer.close()` inside the class.
@inline(__always)
private func Darwin_close(_ fd: Int32) {
	_ = close(fd)
}
