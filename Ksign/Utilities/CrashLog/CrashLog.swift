//
//  CrashLog.swift
//  Ksign
//

import Foundation

/// The session log on disk (Documents/Logs), which survives a crash, and the
/// crash reports kept from it. The log shown in Settings → Logs lives in
/// memory and was lost with the app; this one ends with the cause and the
/// backtrace (KSCrashLog.c) and is offered at the next launch.
final class CrashLog: ObservableObject {
	static let shared = CrashLog()

	/// A saved log, for sheets and lists.
	struct SavedLog: Identifiable, Hashable {
		let url: URL
		var id: URL { url }
		var isCrash: Bool { url.lastPathComponent.hasPrefix("Crash ") }
	}

	/// Crash report of the previous session, offered once at launch.
	@Published var unseenCrash: SavedLog?
	/// The log shown in a sheet from the launch alert.
	@Published var presented: SavedLog?
	@Published var isAlertPresented = false

	let folder = URL.documentsDirectory.appendingPathComponent("Logs", isDirectory: true)
	private var _sessionURL: URL { folder.appendingPathComponent("Current Session.log") }
	var previousSessionURL: URL { folder.appendingPathComponent("Previous Session.log") }
	private var _started = false
	private var _offered = false

	private init() {}

	/// First thing at launch: keeps the last session's log (as a crash report
	/// if it ended in one) and starts a new one.
	func start() {
		guard !_started else { return }
		_started = true
		let fileManager = FileManager.default
		try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)

		if fileManager.fileExists(atPath: _sessionURL.path) {
			if Self._endsInCrash(_sessionURL) {
				let formatter = DateFormatter()
				formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
				let report = folder.appendingPathComponent("Crash \(formatter.string(from: Date())).log")
				if (try? fileManager.moveItem(at: _sessionURL, to: report)) != nil {
					unseenCrash = SavedLog(url: report)
				}
				_prune()
			} else {
				try? fileManager.removeItem(at: previousSessionURL)
				try? fileManager.moveItem(at: _sessionURL, to: previousSessionURL)
			}
		}

		guard ks_crashlog_install(_sessionURL.path) == 0 else { return }
		NSSetUncaughtExceptionHandler { exception in
			let stack = exception.callStackSymbols.joined(separator: "\n")
			CrashLog.shared.write("\n*** Uncaught exception: \(exception.name.rawValue): \(exception.reason ?? "")\n\(stack)\n")
		}
		write(Self._header())
	}

	func write(_ text: String) {
		text.utf8CString.withUnsafeBufferPointer { buffer in
			ks_crashlog_write(buffer.baseAddress, buffer.count - 1)
		}
	}

	func write(_ data: Data) {
		data.withUnsafeBytes { raw in
			ks_crashlog_write(raw.baseAddress?.assumingMemoryBound(to: CChar.self), raw.count)
		}
	}

	/// Saved crash reports, newest first.
	var crashReports: [SavedLog] {
		let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
		return names
			.filter { $0.hasPrefix("Crash ") && $0.hasSuffix(".log") }
			.sorted(by: >)
			.map { SavedLog(url: folder.appendingPathComponent($0)) }
	}

	var previousSession: SavedLog? {
		FileManager.default.fileExists(atPath: previousSessionURL.path) ? SavedLog(url: previousSessionURL) : nil
	}

	func remove(_ log: SavedLog) {
		try? FileManager.default.removeItem(at: log.url)
		objectWillChange.send()
	}

	/// Shows the launch alert once, after the first screen is up.
	@MainActor
	func offerUnseenCrash() {
		guard unseenCrash != nil, !_offered else { return }
		_offered = true
		Task { @MainActor in
			try? await Task.sleep(nanoseconds: 600_000_000)
			isAlertPresented = true
		}
	}

	// MARK: Private

	/// Keeps the ten newest crash reports.
	private func _prune() {
		for old in crashReports.dropFirst(10) {
			try? FileManager.default.removeItem(at: old.url)
		}
	}

	/// The crash marker is written at the end, so the tail is enough.
	private static func _endsInCrash(_ url: URL) -> Bool {
		guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
		defer { try? handle.close() }
		let size = (try? handle.seekToEnd()) ?? 0
		try? handle.seek(toOffset: size > 2_000_000 ? size - 2_000_000 : 0)
		guard let tail = try? handle.readToEnd() else { return false }
		return tail.range(of: Data(KS_CRASH_MARKER.utf8)) != nil
	}

	private static func _header() -> String {
		var system = utsname()
		uname(&system)
		let model = withUnsafeBytes(of: &system.machine) { raw in
			String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
		}
		let info = Bundle.main.infoDictionary
		let version = info?["CFBundleShortVersionString"] as? String ?? "?"
		let build = info?["CFBundleVersion"] as? String ?? "?"
		let formatter = ISO8601DateFormatter()
		let os = ProcessInfo.processInfo.operatingSystemVersionString
		return "Ksign \(version) (\(build)) · iOS \(os) · \(model) · \(formatter.string(from: Date()))\n\n"
	}
}
