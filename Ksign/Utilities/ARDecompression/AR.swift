//
//  SwiftAR.swift
//  SwiftAR
//
//  Created by nekohaxx on 8/18/24.
//

import Foundation

/// Reads the members of an `ar` archive (a .deb tweak). The file comes from
/// anywhere: anything unexpected in it is an error, never a crash. Checked by
/// scripts/SigningChecks.swift.
final class AR {
	private static let _headerSize = 60
	private let _data: Data
	
	init(with url: URL) throws {
		_data = try Data(contentsOf: url, options: .mappedIfSafe)
	}
	
	init(data: Data) {
		_data = data
	}
	
	func extract() throws -> [ARFileModel] {
		guard _data.starts(with: Data("!<arch>\n".utf8)) else {
			throw ARError.badArchive("Invalid magic")
		}
		
		var files: [ARFileModel] = []
		var offset = 8
		// Fewer bytes than a header after the last member is padding.
		while _data.count - offset >= Self._headerSize {
			let file = try _member(at: offset)
			files.append(file)
			offset += Self._headerSize + file.size
			offset += offset % 2
		}
		return files
	}
	
	private func _member(at offset: Int) throws -> ARFileModel {
		func field(_ start: Int, _ length: Int) -> String {
			let first = _data.startIndex + offset + start
			return String(decoding: _data[first..<(first + length)], as: UTF8.self)
				.trimmingCharacters(in: .whitespaces)
		}
		
		guard let size = Int(field(48, 10)), size >= 0, size <= _data.count - offset - Self._headerSize else {
			throw ARError.badArchive("Invalid size")
		}
		
		// GNU ar ends names with a slash. The name becomes a file name: it must
		// not lead to another folder.
		var name = field(0, 16)
		if name.hasSuffix("/") { name.removeLast() }
		guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
			throw ARError.badArchive("Invalid name")
		}
		
		let content = _data.startIndex + offset + Self._headerSize
		return ARFileModel(
			name: name,
			// Often left blank; nothing depends on them.
			modificationDate: Date(timeIntervalSince1970: Double(Int(field(16, 12)) ?? 0)),
			ownerId: Int(field(28, 6)) ?? 0,
			groupId: Int(field(34, 6)) ?? 0,
			mode: Int(field(40, 8)) ?? 0,
			size: size,
			// A slice, not a copy: the file stays mapped, not loaded.
			content: _data[content..<(content + size)]
		)
	}
}

enum ARError: LocalizedError {
	case badArchive(String)
	
	var errorDescription: String? {
		switch self {
		case .badArchive(let reason): "The .deb file is damaged (\(reason))."
		}
	}
}

extension URL {
	/// `path`, as named in an archive, inside this folder; nil if it would lead
	/// out of it ("../../Library/..."), which a normal archive never does.
	func appendingArchivePath(_ path: String) -> URL? {
		let components = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
		guard !components.contains("..") else { return nil }
		return components.reduce(self) { $0.appendingPathComponent(String($1)) }
	}
}
