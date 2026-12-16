//
//  PackageCache.swift
//  Ksign
//

import Foundation

/// Packaged copies (.ipa) kept next to each app in the library, so that
/// installing or exporting the same app again needs no packaging.
///
/// A copy is named after the app's file fingerprint and the compression level:
/// if any file of the app changes, the name no longer matches and the app is
/// packaged again. Deleting the app deletes its folder, copy included.
enum PackageCache {
	private static let prefix = ".ksign-package-"

	static func url(for app: URL, fingerprint: String, level: Int) -> URL {
		app.deletingLastPathComponent()
			.appendingPathComponent("\(prefix)\(level)-\(fingerprint).ipa")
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

	static func removeAll() {
		for file in _files {
			try? FileManager.default.removeItem(at: file)
		}
	}
}
