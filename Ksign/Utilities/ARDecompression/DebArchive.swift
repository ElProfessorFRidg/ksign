//
//  DebArchive.swift
//  Ksign
//

import Foundation
import SWCompression

/// Extracts the files that a .deb (a tweak) installs.
///
/// Never holds the archive in memory: the .deb is mapped, its content is
/// decompressed 1 MB at a time to a temporary file, and that file is read one
/// entry at a time. The three used to be whole in memory at once.
enum DebArchive {
	static func extract(_ deb: URL, to folder: URL, progress: ((Double) -> Void)? = nil) throws {
		let members = try AR(with: deb).extract()
		for member in members where member.name.hasPrefix("data.tar") {
			let tar = FileManager.default.temporaryDirectory.appendingPathComponent("Deb_\(UUID().uuidString).tar")
			defer { try? FileManager.default.removeItem(at: tar) }
			guard try _decompress(member, to: tar) else {
				print("Skipped, unknown compression: \(member.name)")
				continue
			}
			progress?(0.7)
			try _extractTar(tar, to: folder)
			progress?(0.9)
		}
	}
	
	/// The system's decoder comes first for the two usual formats: SWCompression
	/// is written in Swift and took many seconds on a large tweak. It still
	/// handles the rest, and anything the system refuses, so a damaged file
	/// gives the same error as before. Returns false for an unknown format.
	private static func _decompress(_ member: ARFileModel, to tar: URL) throws -> Bool {
		let data = member.content
		switch member.name {
		case "data.tar":
			try data.write(to: tar)
		case "data.tar.xz":
			if !SystemDecompression.xz(data, to: tar) { try XZArchive.unarchive(archive: Data(data)).write(to: tar) }
		case "data.tar.gz":
			if !SystemDecompression.gzip(data, to: tar) { try GzipArchive.unarchive(archive: Data(data)).write(to: tar) }
		case "data.tar.lzma":
			try LZMA.decompress(data: Data(data)).write(to: tar)
		case "data.tar.bz2":
			try BZip2.decompress(data: Data(data)).write(to: tar)
		default:
			return false
		}
		return true
	}
	
	/// Links and other special types are ignored.
	private static func _extractTar(_ tar: URL, to folder: URL) throws {
		let fileManager = FileManager.default
		let handle = try FileHandle(forReadingFrom: tar)
		defer { try? handle.close() }
		var reader = TarReader(fileHandle: handle)
		var isAtEnd = false
		while !isAtEnd {
			try reader.process { (entry: TarEntry?) throws -> Void in
				guard let entry else {
					isAtEnd = true
					return
				}
				guard let path = folder.appendingArchivePath(entry.info.name) else {
					print("Skipped, outside the archive: \(entry.info.name)")
					return
				}
				if entry.info.type == .directory {
					try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
				} else if entry.info.type == .regular {
					// Archives do not always list the folder before its files.
					try fileManager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
					try entry.data?.write(to: path)
				}
			}
		}
	}
}
