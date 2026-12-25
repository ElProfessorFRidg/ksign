//
//  HashPreparer.swift
//  Ksign
//

import Foundation
import Zsign

/// Hashes the files of an app before it is signed. That is most of the work of
/// signing, and it depends neither on the certificate nor on the options, so it
/// is done after an import or while the signing screen is open.
///
/// The result is a small file kept next to the app (deleted with it). Signing
/// checks the size and date of each file: one that changed is hashed again.
actor HashPreparer {
	static let shared = HashPreparer()
	
	private var _waiting: [URL] = []
	private var _current: (app: URL, task: Task<Void, Never>)?
	
	static func file(for app: URL) -> URL {
		app.deletingLastPathComponent().appendingPathComponent(".ksign-hashes")
	}
	
	/// Returns at once: apps are read one after the other, in the background.
	func prepare(_ app: URL) {
		guard _current?.app.path != app.path, !_waiting.contains(where: { $0.path == app.path }) else { return }
		_waiting.append(app)
		_next()
	}
	
	/// Before signing: lets the work on this app finish if it has started. If
	/// not, it is dropped, since signing is about to read the same files.
	func ready(_ app: URL) async {
		_waiting.removeAll { $0.path == app.path }
		if let current = _current, current.app.path == app.path {
			await current.task.value
		}
	}
	
	private func _next() {
		guard _current == nil, !_waiting.isEmpty else { return }
		let app = _waiting.removeFirst()
		let task = Task.detached(priority: .utility) {
			_ = Zsign.prepareHashes(appPath: app.path, file: Self.file(for: app).path)
		}
		_current = (app, task)
		Task {
			await task.value
			_current = nil
			_next()
		}
	}
}
