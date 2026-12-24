//
//  PackageCache.swift
//  Ksign
//

import Foundation

/// How an app is packaged, depending on what the .ipa is for.
enum PackageFormat {
	/// A plain ZIP: exported apps, with the compression level from Settings, and
	/// the idevice method (level 0).
	case zip(level: Int)
	/// Never compressed, and laid out for iOS to extract it while it downloads
	/// it: the server method.
	case streamable

	/// Part of the kept copy's name. "0" already names plain copies kept by
	/// earlier versions.
	var id: String {
		switch self {
		case .zip(let level): return "\(level)"
		case .streamable: return "s"
		}
	}
}

/// Packaged copies (.ipa) kept next to each app in the library, so that
/// installing or exporting the same app again needs no packaging.
///
/// A copy is named after the app's file fingerprint and the package format:
/// if any file of the app changes, the name no longer matches and the app is
/// packaged again. Deleting the app deletes its folder, copy included.
enum PackageCache {
	private static let prefix = ".ksign-package-"

	static func url(for app: URL, fingerprint: String, format: PackageFormat) -> URL {
		app.deletingLastPathComponent()
			.appendingPathComponent("\(prefix)\(format.id)-\(fingerprint).ipa")
	}

	/// Moves a finished package into place and removes outdated copies of the same app.
	static func store(_ package: URL, as destination: URL) throws {
		let fileManager = FileManager.default
		let folder = destination.deletingLastPathComponent()
		for file in (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
		where file.hasPrefix(prefix) && file != destination.lastPathComponent {
			try? fileManager.removeItem(at: folder.appendingPathComponent(file))
		}
		do {
			try fileManager.moveItem(at: package, to: destination)
		} catch where fileManager.fileExists(atPath: destination.path) {
			// Packaged at the same time by another install: keep that one.
			try? fileManager.removeItem(at: package)
		}
		// Can be several GB: not worth an iCloud backup, it is rebuilt when needed.
		var copy = destination
		var values = URLResourceValues()
		values.isExcludedFromBackup = true
		try? copy.setResourceValues(values)
	}

	private static var _folders: [URL] {
		let fileManager = FileManager.default
		return [fileManager.signed, fileManager.unsigned].flatMap { root in
			((try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
		}
	}

	private static var _files: [URL] {
		_folders.flatMap { folder in
			((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
				.filter { $0.hasPrefix(prefix) }
				.map { folder.appendingPathComponent($0) }
		}
	}

	static var totalSize: Int64 {
		_files.reduce(0) { total, file in
			total + Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
		}
	}

	/// Size of the kept copies in one app folder (Signed/<uuid> or Unsigned/<uuid>).
	static func size(in folder: URL) -> Int64 {
		((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
			.filter { $0.hasPrefix(prefix) }
			.reduce(0) { total, name in
				let file = folder.appendingPathComponent(name)
				return total + Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
			}
	}

	static func removeAll() {
		for file in _files {
			try? FileManager.default.removeItem(at: file)
		}
	}
}

extension FileManager {
	/// Space a file or folder takes on disk (allocated, so clones and sparse
	/// files count as the system counts them).
	func allocatedSize(of url: URL) -> Int64 {
		let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isDirectoryKey]
		guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
		guard values.isDirectory == true else { return Int64(values.totalFileAllocatedSize ?? 0) }
		guard let enumerator = enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
		var total: Int64 = 0
		for case let file as URL in enumerator {
			total += Int64((try? file.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0)
		}
		return total
	}
}
