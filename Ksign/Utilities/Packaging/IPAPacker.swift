//
//  IPAPacker.swift
//  Ksign
//

import Foundation

/// Writes an IPA (a ZIP with `Payload/<App>.app/...`) with stored, uncompressed
/// entries, straight from the app folder.
///
/// Compared with zipping a copied `Payload` folder through minizip at level 0:
/// no copy of the app, one read and one write per file with 4 MB buffers
/// (minizip reads 16 KB at a time and still runs every byte through deflate),
/// and CRC-32 computed by the CPU's CRC instructions. ZIP64 records are added
/// only when the archive needs them (over 4 GB or 65,535 entries).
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

	/// - Parameter streamable: writes what iOS needs to extract the package while
	///   it downloads it (see `StreamingZip`). Packages with a file over 4 GB,
	///   which that format cannot describe, are written without it.
	static func pack(
		_ manifest: Manifest,
		to output: URL,
		streamable: Bool = false,
		progress: ((Double) -> Void)? = nil
	) throws {
		let streamable = streamable && manifest.entries.allSatisfy { $0.size < zip64Limit }
		let writer = try Writer(path: output.path, storesModes: streamable)
		var central: [CentralRecord] = []
		central.reserveCapacity(manifest.entries.count + 2)
		var done: UInt64 = 0
		let total = max(manifest.totalBytes, 1)

		do {
			if streamable {
				let modified = manifest.entries.first?.modified ?? 0
				let metadata = try StreamingZip.metadata(for: manifest)
				central.append(try writer.addEntry(Entry(
					name: StreamingZip.folder, path: "", mode: StreamingZip.directoryMode, size: 0, modified: modified
				)))
				central.append(try writer.addEntry(Entry(
					name: StreamingZip.metadataName, path: "", mode: StreamingZip.fileMode, size: UInt64(metadata.count), modified: modified
				), contents: metadata))
			}
			for entry in manifest.entries {
				let record = try writer.addEntry(entry)
				central.append(record)
				done += entry.size
				progress?(Double(done) / Double(total))
			}
			try writer.finish(central)
		} catch {
			writer.close()
			unlink(output.path)
			throw error
		}
		writer.close()
		progress?(1)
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

	struct CentralRecord {
		let name: [UInt8]
		let crc: UInt32
		let size: UInt64
		let offset: UInt64
		let mode: mode_t
		let isDirectory: Bool
		let dosTime: UInt16
		let dosDate: UInt16
		let utf8: Bool
	}

	private static let bufferSize = 4 << 20
	/// Sizes and offsets from this value on are written as ZIP64. Lowered by the tests.
	static var zip64Limit: UInt64 = 0xFFFF_FFFF

	/// Sequential writer with one 4 MB buffer that file data is read straight into.
	final class Writer {
		private let fd: Int32
		private let buffer: UnsafeMutableRawPointer
		private var count = 0
		/// File offset of `buffer[0]`.
		private var flushed: UInt64 = 0
		private var isClosed = false
		private let storesModes: Bool

		var offset: UInt64 { flushed + UInt64(count) }

		init(path: String, storesModes: Bool = false) throws {
			self.storesModes = storesModes
			fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
			guard fd >= 0 else { throw PackError.writeFailed(errno) }
			buffer = UnsafeMutableRawPointer.allocate(byteCount: IPAPacker.bufferSize, alignment: 16)
		}

		deinit {
			close()
			buffer.deallocate()
		}

		func close() {
			guard !isClosed else { return }
			isClosed = true
			Darwin_close(fd)
		}

		private func flush() throws {
			var start = 0
			while start < count {
				let written = write(fd, buffer + start, count - start)
				if written < 0 {
					if errno == EINTR { continue }
					throw PackError.writeFailed(errno)
				}
				start += written
			}
			flushed += UInt64(count)
			count = 0
		}

		private func append(_ bytes: [UInt8]) throws {
			try bytes.withUnsafeBytes { raw in
				var source = raw.baseAddress!
				var remaining = raw.count
				while remaining > 0 {
					if count == IPAPacker.bufferSize { try flush() }
					let chunk = min(remaining, IPAPacker.bufferSize - count)
					(buffer + count).copyMemory(from: source, byteCount: chunk)
					count += chunk
					source += chunk
					remaining -= chunk
				}
			}
		}

		/// Writes over bytes already written: in the buffer if still there, on disk otherwise.
		private func patch(at position: UInt64, _ bytes: [UInt8]) throws {
			// Part already on disk (the header can straddle a flush)...
			let onDisk = position < flushed ? Int(min(UInt64(bytes.count), flushed - position)) : 0
			if onDisk > 0 {
				let result = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, onDisk, off_t(position)) }
				guard result == onDisk else { throw PackError.writeFailed(errno) }
			}
			// ...and the rest still in the buffer.
			if onDisk < bytes.count {
				let start = Int(position + UInt64(onDisk) - flushed)
				bytes.withUnsafeBytes { raw in
					(buffer + start).copyMemory(from: raw.baseAddress! + onDisk, byteCount: raw.count - onDisk)
				}
			}
		}

		/// - Parameter contents: written instead of the file at `entry.path`.
		func addEntry(_ entry: Entry, contents: [UInt8]? = nil) throws -> CentralRecord {
			let name = Array(entry.name.utf8)
			let utf8 = name.contains { $0 >= 0x80 }
			let (dosTime, dosDate) = IPAPacker.dosDateTime(entry.modified)
			let headerOffset = offset
			// Sizes are known up front; only the CRC is patched in after the data.
			let needsZip64 = entry.size >= IPAPacker.zip64Limit
			let modeField = storesModes ? StreamingZip.modeField(for: entry.mode) : []

			var header = ByteWriter()
			header.u32(0x0403_4B50)
			header.u16(needsZip64 ? 45 : 20)
			header.u16(utf8 ? 0x0800 : 0)
			header.u16(0) // stored
			header.u16(dosTime)
			header.u16(dosDate)
			header.u32(0) // CRC, patched below
			header.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(entry.size))
			header.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(entry.size))
			header.u16(UInt16(name.count))
			header.u16((needsZip64 ? 20 : 0) + UInt16(modeField.count))
			header.bytes(name)
			if needsZip64 {
				header.u16(0x0001)
				header.u16(16)
				header.u64(entry.size)
				header.u64(entry.size)
			}
			header.bytes(modeField)
			try append(header.data)

			var crc: UInt32 = 0
			if let contents {
				crc = contents.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
				try append(contents)
			} else if entry.isSymlink {
				// A symlink is stored as its target, with the link mode in the attributes.
				var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
				let length = target.withUnsafeMutableBytes { raw in
					readlink(entry.path, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
				}
				guard length >= 0 else { throw PackError.unreadable(entry.path, errno) }
				let bytes = Array(target[0..<length])
				guard UInt64(bytes.count) == entry.size else { throw PackError.unreadable(entry.path, EIO) }
				crc = bytes.withUnsafeBytes { ks_crc32(0, $0.baseAddress, $0.count) }
				try append(bytes)
			} else if !entry.isDirectory {
				crc = try copyFile(entry)
			}

			if crc != 0 {
				try patch(at: headerOffset + 14, ByteWriter.le32(crc))
			}

			return CentralRecord(
				name: name,
				crc: crc,
				size: entry.size,
				offset: headerOffset,
				mode: entry.mode,
				isDirectory: entry.isDirectory,
				dosTime: dosTime,
				dosDate: dosDate,
				utf8: utf8
			)
		}

		/// Reads the file into the output buffer and checksums it there: no extra copy.
		private func copyFile(_ entry: Entry) throws -> UInt32 {
			let input = open(entry.path, O_RDONLY)
			guard input >= 0 else { throw PackError.unreadable(entry.path, errno) }
			defer { Darwin_close(input) }

			var crc: UInt32 = 0
			var remaining = entry.size
			while remaining > 0 {
				if count == IPAPacker.bufferSize { try flush() }
				let room = min(UInt64(IPAPacker.bufferSize - count), remaining)
				let got = read(input, buffer + count, Int(room))
				if got < 0 {
					if errno == EINTR { continue }
					throw PackError.unreadable(entry.path, errno)
				}
				// The file shrank while packing: the size in the header would be wrong.
				guard got > 0 else { throw PackError.unreadable(entry.path, EIO) }
				crc = ks_crc32(crc, buffer + count, got)
				count += got
				remaining -= UInt64(got)
			}
			return crc
		}

		func finish(_ records: [CentralRecord]) throws {
			let centralStart = offset
			for record in records {
				let sizeOverflow = record.size >= IPAPacker.zip64Limit
				let offsetOverflow = record.offset >= IPAPacker.zip64Limit
				let zip64 = sizeOverflow || offsetOverflow
				var extra = ByteWriter()
				if zip64 {
					var fields = ByteWriter()
					if sizeOverflow {
						fields.u64(record.size)
						fields.u64(record.size)
					}
					if offsetOverflow { fields.u64(record.offset) }
					extra.u16(0x0001)
					extra.u16(UInt16(fields.data.count))
					extra.bytes(fields.data)
				}

				let type: UInt32 = record.isDirectory ? 0x10 : 0
				var header = ByteWriter()
				header.u32(0x0201_4B50)
				header.u16((3 << 8) | (zip64 ? 45 : 20)) // made by UNIX: keeps permissions
				header.u16(zip64 ? 45 : 20)
				header.u16(record.utf8 ? 0x0800 : 0)
				header.u16(0)
				header.u16(record.dosTime)
				header.u16(record.dosDate)
				header.u32(record.crc)
				header.u32(sizeOverflow ? 0xFFFF_FFFF : UInt32(record.size))
				header.u32(sizeOverflow ? 0xFFFF_FFFF : UInt32(record.size))
				header.u16(UInt16(record.name.count))
				header.u16(UInt16(extra.data.count))
				header.u16(0) // comment
				header.u16(0) // disk
				header.u16(0) // internal attributes
				header.u32((UInt32(record.mode) << 16) | type)
				header.u32(offsetOverflow ? 0xFFFF_FFFF : UInt32(record.offset))
				header.bytes(record.name)
				header.bytes(extra.data)
				try append(header.data)
			}
			let centralSize = offset - centralStart
			let entryCount = UInt64(records.count)
			let needsZip64 = entryCount >= 0xFFFF
				|| centralStart >= IPAPacker.zip64Limit
				|| centralSize >= IPAPacker.zip64Limit

			var end = ByteWriter()
			if needsZip64 {
				let recordStart = offset
				end.u32(0x0606_4B50)
				end.u64(44)
				end.u16((3 << 8) | 45)
				end.u16(45)
				end.u32(0)
				end.u32(0)
				end.u64(entryCount)
				end.u64(entryCount)
				end.u64(centralSize)
				end.u64(centralStart)
				// Locator
				end.u32(0x0706_4B50)
				end.u32(0)
				end.u64(recordStart)
				end.u32(1)
			}
			end.u32(0x0605_4B50)
			end.u16(0)
			end.u16(0)
			end.u16(needsZip64 ? 0xFFFF : UInt16(entryCount))
			end.u16(needsZip64 ? 0xFFFF : UInt16(entryCount))
			end.u32(centralSize >= IPAPacker.zip64Limit ? 0xFFFF_FFFF : UInt32(centralSize))
			end.u32(centralStart >= IPAPacker.zip64Limit ? 0xFFFF_FFFF : UInt32(centralStart))
			end.u16(0)
			try append(end.data)
			try flush()
		}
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
