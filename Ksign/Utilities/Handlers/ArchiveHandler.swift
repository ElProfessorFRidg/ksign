//
//  ArchiveHandler.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import Foundation
import UIKit.UIApplication
import SwiftUI
import IDeviceSwift

final class ArchiveHandler: NSObject {
	@ObservedObject var viewModel: InstallerStatusViewModel
	
	private let _fileManager = FileManager.default
	private var _appUrl: URL?
	private var _app: AppInfoPresentable
	
	init(app: AppInfoPresentable, viewModel: InstallerStatusViewModel) {
		self.viewModel = viewModel
		self._app = app
		super.init()
	}
	
	/// Finds the app to package. It is no longer copied into a Payload folder:
	/// the packer reads it in place.
	func move() async throws {
		guard let appUrl = Storage.shared.getAppDirectory(for: _app) else {
			throw SigningFileHandlerError.appNotFound
		}
		_appUrl = appUrl
	}
	
	/// The app as an .ipa to install, built while it is sent: nothing is written
	/// to disk, so it takes neither time nor space.
	///
	/// Stored, not compressed: iOS extracts the .ipa while it receives it
	/// ("Sending Payload"), on one core, and inflating deflated files there is
	/// slower than reading a bigger package from this device. The idevice method
	/// uploads the .ipa whole before iOS extracts it.
	func installPackage() async throws -> StoredPackage {
		guard let appUrl = _appUrl else {
			throw SigningFileHandlerError.appNotFound
		}
		let isStreamed = UserDefaults.standard.integer(forKey: "Feather.installationMethod") != 1
		let package = try await Task.detached(priority: .userInitiated) {
			try StoredPackage(app: appUrl, streamable: isStreamed)
		}.value
		let viewModel = self.viewModel
		await MainActor.run { viewModel.packageProgress = 1 }
		return package
	}
	
	/// The app as an .ipa file to export, with the compression level from
	/// Settings. Kept next to the app: exporting it again reuses that copy as
	/// long as no file of the app changed.
	func archive() async throws -> URL {
		guard let appUrl = _appUrl else {
			throw SigningFileHandlerError.appNotFound
		}
		let job = await PackagingQueue.shared.job(
			for: appUrl,
			level: Self.getCompressionLevel(),
			// .background is throttled for CPU and disk by iOS, while the user
			// watches the progress bar.
			priority: .userInitiated
		)
		let viewModel = self.viewModel
		let app = _app
		let name = Storage.shared.onContext { app.name } ?? appUrl.deletingPathExtension().lastPathComponent
		let watcher = Task { @MainActor in
			let start = Date()
			let taskID = "package_\(appUrl.path.md5)"
			var showsSystemProgress = false
			while !Task.isCancelled {
				let progress = job.progress
				viewModel.packageProgress = progress
				// Big apps take a while: iOS 26 shows it as a Live Activity.
				if #available(iOS 26.0, *) {
					if !showsSystemProgress, progress < 0.5, Date().timeIntervalSince(start) > 1 {
						showsSystemProgress = true
						BackgroundTaskManager.shared.startTask(for: taskID, title: name, subtitle: .localized("Preparing"))
					}
					if showsSystemProgress {
						BackgroundTaskManager.shared.updateProgress(for: taskID, progress: progress)
					}
				}
				try? await Task.sleep(nanoseconds: 100_000_000)
			}
			if #available(iOS 26.0, *), showsSystemProgress {
				BackgroundTaskManager.shared.stopTask(for: taskID, success: job.progress >= 1)
			}
		}
		defer { watcher.cancel() }
		let package = try await job.task.value
		await MainActor.run { viewModel.packageProgress = 1 }
		return package
	}
	
	/// Packages `appUrl`, or returns its kept copy when it is still current.
	nonisolated static func package(
		appUrl: URL,
		level: Int,
		progress: @escaping (Double) -> Void
	) throws -> URL {
		// Reading the file list is enough to know if the kept copy is current.
		let manifest = try IPAPacker.scan(app: appUrl)
		let cached = PackageCache.url(for: appUrl, fingerprint: manifest.fingerprint, level: level)
		let fileManager = FileManager.default
		if fileManager.fileExists(atPath: cached.path) {
			progress(1)
			return cached
		}
		
		let workDir = fileManager.temporaryDirectory
			.appendingPathComponent("FeatherInstall_\(UUID().uuidString)", isDirectory: true)
		try fileManager.createDirectoryIfNeeded(at: workDir)
		defer { try? fileManager.removeItem(at: workDir) }
		let package = workDir.appendingPathComponent("Archive.ipa")
		
		// ZipCompression: none, fastest, default, smallest.
		let levels = [0, 1, 6, 9]
		try IPAPacker.pack(manifest, to: package, level: levels[min(max(level, 0), levels.count - 1)], progress: progress)
		
		// The temporary folder is on the same volume: a rename, not a copy.
		try PackageCache.store(package, as: cached)
		return cached
	}
	
	func moveToArchive(_ package: URL, shouldOpen: Bool = false) async throws -> URL? {
		let app = _app
		let (name, version) = Storage.shared.onContext { (app.name ?? "App", app.version ?? "0") }
		// A slash in the name would make it a folder that does not exist.
		let fileName = "\(name)_\(version)_\(Int(Date().timeIntervalSince1970)).ipa"
			.replacingOccurrences(of: "/", with: "-")
			.replacingOccurrences(of: ":", with: "-")
		let dest = _fileManager.archives.appendingPathComponent(fileName)
		
		// The package is kept for later installs: copy it (a clone on APFS,
		// instant and without using more space) instead of moving it.
		try _fileManager.cloneItem(
			at: package,
			to: dest
		)
		
		if shouldOpen {
			await MainActor.run {
				UIApplication.open(FileManager.default.archives.toSharedDocumentsURL()!)
			}
		}
		
		return dest
	}
	
	nonisolated static func getCompressionLevel() -> Int {
		UserDefaults.standard.integer(forKey: "Feather.compressionLevel")
	}
}

/// One packaging job per app at a time, shared by the exports started meanwhile.
actor PackagingQueue {
	static let shared = PackagingQueue()
	
	final class Job: @unchecked Sendable {
		private let _lock = NSLock()
		private var _progress = 0.0
		fileprivate(set) var task: Task<URL, Error>!
		
		var progress: Double {
			_lock.lock(); defer { _lock.unlock() }
			return _progress
		}
		
		fileprivate func setProgress(_ value: Double) {
			_lock.lock(); _progress = value; _lock.unlock()
		}
	}
	
	private var _jobs: [String: Job] = [:]
	
	/// Joins the running job for this app, or starts one. Awaiting a job from a
	/// higher priority raises the job's priority.
	func job(for appUrl: URL, level: Int, priority: TaskPriority) -> Job {
		let key = "\(level):\(appUrl.standardizedFileURL.path)"
		if let job = _jobs[key] { return job }
		let job = Job()
		job.task = Task.detached(priority: priority) {
			defer { Task { await self._finish(key) } }
			return try ArchiveHandler.package(appUrl: appUrl, level: level, progress: job.setProgress)
		}
		_jobs[key] = job
		return job
	}
	
	private func _finish(_ key: String) {
		_jobs[key] = nil
	}
}
