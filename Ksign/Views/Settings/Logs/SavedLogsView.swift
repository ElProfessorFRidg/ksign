//
//  SavedLogsView.swift
//  Ksign
//

import SwiftUI

// MARK: - SavedLogsView
/// Crash reports and the previous session's log, kept on disk.
struct SavedLogsView: View {
	@ObservedObject private var _crashLog = CrashLog.shared

	var body: some View {
		List {
			let crashes = _crashLog.crashReports
			if !crashes.isEmpty {
				Section(.localized("Crash Reports")) {
					ForEach(crashes) { log in
						_row(log, title: _title(of: log), systemImage: "exclamationmark.triangle.fill", tint: .red)
					}
					.onDelete { offsets in
						offsets.map { crashes[$0] }.forEach(_crashLog.remove)
					}
				}
			}
			if let previous = _crashLog.previousSession {
				Section {
					_row(previous, title: .localized("Previous Session"), systemImage: "clock.arrow.circlepath", tint: .secondary)
				}
			}
			if crashes.isEmpty && _crashLog.previousSession == nil {
				Text(.localized("No saved logs"))
					.foregroundStyle(.secondary)
			}
		}
		.navigationTitle(.localized("Saved Logs"))
		.navigationBarTitleDisplayMode(.inline)
	}

	private func _row(_ log: CrashLog.SavedLog, title: String, systemImage: String, tint: Color) -> some View {
		NavigationLink {
			LogFileView(log: log)
		} label: {
			Label {
				VStack(alignment: .leading, spacing: 2) {
					Text(verbatim: title)
					if let size = (try? log.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
						Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
							.font(.caption)
							.foregroundStyle(.secondary)
					}
				}
			} icon: {
				Image(systemName: systemImage).foregroundStyle(tint)
			}
		}
	}

	/// "Crash 2026-12-20 14.03.07.log" → the date and time, in the user's format.
	private func _title(of log: CrashLog.SavedLog) -> String {
		let stamp = log.url.deletingPathExtension().lastPathComponent.dropFirst("Crash ".count)
		let parser = DateFormatter()
		parser.dateFormat = "yyyy-MM-dd HH.mm.ss"
		guard let date = parser.date(from: String(stamp)) else { return String(stamp) }
		return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .medium)
	}
}

// MARK: - LogFileView
/// One saved log, scrolled to its end (where a crash is), shareable as a file.
struct LogFileView: View {
	let log: CrashLog.SavedLog
	/// In the launch sheet; pushed screens have Back instead.
	var showsClose = false
	@Environment(\.dismiss) private var _dismiss
	@State private var _lines: [String]?
	@State private var _truncated = false

	private static let _maxLines = 5_000

	var body: some View {
		Group {
			if let lines = _lines {
				ScrollViewReader { proxy in
					ScrollView {
						LazyVStack(alignment: .leading, spacing: 0) {
							if _truncated {
								Text(.localized("Earlier lines are in the shared file."))
									.font(.caption)
									.foregroundStyle(.secondary)
									.padding()
							}
							ForEach(lines.indices, id: \.self) { index in
								let line = lines[index]
								Text(verbatim: line)
									.font(.system(size: 12, design: .monospaced))
									.foregroundStyle(_isCrashLine(line) ? Color.red : Color.primary)
									.textSelection(.enabled)
									.frame(maxWidth: .infinity, alignment: .leading)
									.padding(.horizontal)
									.padding(.vertical, 1)
									.id(index)
							}
						}
					}
					.onAppear {
						if let last = lines.indices.last { proxy.scrollTo(last, anchor: .bottom) }
					}
				}
			} else {
				ProgressView()
			}
		}
		.navigationTitle(log.isCrash ? String.localized("Crash Report") : String.localized("Previous Session"))
		.navigationBarTitleDisplayMode(.inline)
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				ShareLink(item: log.url)
			}
			if showsClose {
				ToolbarItem(placement: .topBarLeading) {
					Button(.localized("Close")) { _dismiss() }
				}
			}
		}
		.task { await _load() }
	}

	private func _isCrashLine(_ line: String) -> Bool {
		line.hasPrefix(KS_CRASH_MARKER) || line.hasPrefix("*** Uncaught exception") || line.contains("Fatal error")
	}

	/// Read off the main thread; only the end is shown (logs can reach 8 MB).
	private func _load() async {
		let url = log.url
		let maxLines = Self._maxLines
		let (lines, truncated) = await Task.detached(priority: .userInitiated) { () -> ([String], Bool) in
			guard let data = try? Data(contentsOf: url) else { return ([], false) }
			let all = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
			let tail = all.suffix(maxLines).map(String.init)
			return (tail, all.count > maxLines)
		}.value
		_truncated = truncated
		_lines = lines
	}
}
