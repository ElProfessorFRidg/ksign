//
//  FileClone.swift
//  Ksign
//

import Foundation

extension FileManager {
	/// Copies a file or a whole folder with APFS copy-on-write.
	///
	/// One `clonefile()` call clones the whole tree in the kernel: no byte is
	/// read or written, the copy uses no extra space until one side changes.
	/// `copyItem` instead walks the tree and copies each of the thousands of
	/// files of an app one by one. Falls back to `copyItem` where cloning is
	/// not possible (another volume, another file system).
	func cloneItem(at source: URL, to destination: URL) throws {
		#if canImport(Darwin)
		if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
			return
		}
		let code = errno
		if code == EEXIST {
			throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
		}
		if code == ENOENT, !fileExists(atPath: source.path) {
			throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: source.path])
		}
		// The destination did not exist before: drop anything a failed clone left.
		try? removeItem(at: destination)
		#endif
		try copyItem(at: source, to: destination)
	}

	/// Whether `url` is inside the app's temporary folder, where files are
	/// ours to move (a finished download, the copy a document picker made).
	func isInTemporaryDirectory(_ url: URL) -> Bool {
		let temp = temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
		return url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(temp)
	}
}
