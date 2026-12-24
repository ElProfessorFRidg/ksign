//
//  ArchiveHandler.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import Foundation
import UIKit.UIApplication
import Zip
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
	
	/// The app as an .ipa. Packaged once and kept next to the app: installing or
	/// exporting it again reuses that copy as long as no file of the app changed.
	/// If the app is already being packaged (in the background after signing),
	/// this waits for that job instead of packaging it twice.
	/// - Parameter forSharing: an exported .ipa uses the compression level from
	///   Settings; one for installing is never compressed (see `installFormat`).
	func archive(forSharing: Bool = false) async throws -> URL {
		guard let appUrl = _appUrl else {
			throw SigningFileHandlerError.appNotFound
		}
		let job = await PackagingQueue.shared.job(
			for: appUrl,
			format: forSharing ? .zip(level: Self.getCompressionLevel()) : Self.installFormat,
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
		format: PackageFormat,
		progress: @escaping (Double) -> Void
	) throws -> URL {
		// Reading the file list is enough to know if the kept copy is current.
		let manifest = try IPAPacker.scan(app: appUrl)
		let cached = PackageCache.url(for: appUrl, fingerprint: manifest.fingerprint, format: format)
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
		
		switch format {
		case .streamable:
			try IPAPacker.pack(manifest, to: package, streamable: true, progress: progress)
		case .zip(level: 0):
			try IPAPacker.pack(manifest, to: package, progress: progress)
		case .zip(let level):
			// Compressed packages still go through Zip's deflate.
			let payloadUrl = workDir.appendingPathComponent("Payload")
			try fileManager.createDirectoryIfNeeded(at: payloadUrl)
			try fileManager.cloneItem(at: appUrl, to: payloadUrl.appendingPathComponent(appUrl.lastPathComponent))
			let zipUrl = workDir.appendingPathComponent("Archive.zip")
			try Zip.zipFiles(
				paths: [payloadUrl],
				zipFilePath: zipUrl,
				password: nil,
				compression: ZipCompression.allCases[min(level, ZipCompression.allCases.count - 1)],
				progress: progress
			)
			try fileManager.moveItem(at: zipUrl, to: package)
		}
		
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
	
	/// Packages for installing are stored, not compressed: iOS extracts the
	/// .ipa while it receives it ("Sending Payload"), on one core, and
	/// inflating deflated files there is slower than reading a bigger file
	/// from this device. Packaging stored is also the fast path (IPAPacker).
	/// The idevice method uploads the .ipa whole before iOS extracts it.
	nonisolated static var installFormat: PackageFormat {
		UserDefaults.standard.integer(forKey: "Feather.installationMethod") == 1 ? .zip(level: 0) : .streamable
	}
	
	nonisolated static func getCompressionLevel() -> Int {
		UserDefaults.standard.integer(forKey: "Feather.compressionLevel")
	}
}

/// One packaging job per app at a time, shared by the background packaging that
/// follows a signing and by installs or exports started meanwhile.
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
	func job(for appUrl: URL, format: PackageFormat, priority: TaskPriority) -> Job {
		let key = "\(format.id):\(appUrl.standardizedFileURL.path)"
		if let job = _jobs[key] { return job }
		let job = Job()
		job.task = Task.detached(priority: priority) {
			defer { Task { await self._finish(key) } }
			return try ArchiveHandler.package(appUrl: appUrl, format: format, progress: job.setProgress)
		}
		_jobs[key] = job
		return job
	}
	
	/// Packages a freshly signed app in the background so that installing it
	/// needs no packaging. Skipped while another job runs (bulk signing), to
	/// avoid competing disk writes; those apps are packaged on install.
	func prepare(_ appUrl: URL, format: PackageFormat) {
		guard _jobs.isEmpty else { return }
		_ = job(for: appUrl, format: format, priority: .utility)
	}
	
	private func _finish(_ key: String) {
		_jobs[key] = nil
	}
}
