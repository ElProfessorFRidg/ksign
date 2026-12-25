//
//  FileManager+trash.swift
//  Ksign
//

import Foundation

extension FileManager {
	private static let _removals = DispatchQueue(label: "ksign.removals", qos: .utility)
	
	/// Removes files or folders without making the caller wait: an app is
	/// thousands of files, deleting them one by one froze the screen. They are
	/// renamed into the temporary folder, which is immediate (they are gone as
	/// soon as this returns), then deleted in the background. If Ksign is closed
	/// before the end, the temporary folder is emptied at the next launch.
	func removeInBackground(_ urls: [URL]) {
		guard !urls.isEmpty else { return }
		let trash = temporaryDirectory.appendingPathComponent("Trash_\(UUID().uuidString)", isDirectory: true)
		try? createDirectory(at: trash, withIntermediateDirectories: true)
		for (index, url) in urls.enumerated() {
			do {
				try moveItem(at: url, to: trash.appendingPathComponent("\(index)"))
			} catch {
				// Nothing there, or it cannot be moved: delete it in place.
				try? removeItem(at: url)
			}
		}
		Self._removals.async {
			try? FileManager.default.removeItem(at: trash)
		}
	}
	
	func removeInBackground(_ url: URL) {
		removeInBackground([url])
	}
	
	/// Everything in the temporary folder.
	func emptyTemporaryDirectory() {
		let files = (try? contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
		removeInBackground(files)
	}
	
	/// Waits for the removals above, for a screen that counts what is left.
	static func waitForRemovals() async {
		await withCheckedContinuation { continuation in
			_removals.async { continuation.resume() }
		}
	}
}
