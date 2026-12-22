//
//  LogsView.swift
//  Ksign
//
//  Created by Nagata Asami on 7/10/25.
//

import SwiftUI

struct LogsView: View {
	@ObservedObject var manager: LogsManager
	@ObservedObject private var _crashLog = CrashLog.shared

	private var _lastId: LogEntry.ID? { manager.entries.last?.id }

	// No navigation stack of its own: Settings pushes it into its stack, and
	// the signing screen wraps it in one.
	var body: some View {
			ScrollViewReader { proxy in
				ScrollView {
					LazyVStack(alignment: .leading, spacing: 0) {
						// Logs of a session that crashed, or of the one before.
						if !_crashLog.crashReports.isEmpty || _crashLog.previousSession != nil {
							NavigationLink {
								SavedLogsView()
							} label: {
								Label(
									_crashLog.crashReports.isEmpty
										? String.localized("Previous Session")
										: String.localized("Crash Reports") + " (\(_crashLog.crashReports.count))",
									systemImage: _crashLog.crashReports.isEmpty ? "clock.arrow.circlepath" : "exclamationmark.triangle.fill"
								)
								.font(.subheadline.weight(.semibold))
								.frame(maxWidth: .infinity, alignment: .leading)
								.padding()
								.background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
							}
							.padding()
						}
						ForEach(manager.entries) { entry in
							Text(entry.message)
								.font(.system(size: 12, weight: .regular, design: .monospaced))
								.textSelection(.enabled)
								.frame(maxWidth: .infinity, alignment: .leading)
								.padding(.horizontal)
								.padding(.vertical, 1)
								.id(entry.id)
						}
					}
				}
				.onAppear { if let id = _lastId { proxy.scrollTo(id, anchor: .bottom) } }
				.onChange(of: manager.entries.count) { _ in
					if let id = _lastId { proxy.scrollTo(id, anchor: .bottom) }
				}
			}
			.toolbar {
				ToolbarItemGroup(placement: .navigationBarTrailing) {
					Button { exportLogs() } label: { Image(systemName: "square.and.arrow.up") }
						.disabled(manager.entries.isEmpty)
					Button { manager.clear() } label: { Image(systemName: "trash") }
					Button {
						if manager.isCapturing { manager.stopCapture() } else { manager.startCapture() }
					} label: {
						Image(systemName: manager.isCapturing ? "pause.circle" : "play.circle")
					}
				}
			}
	}

	private func exportLogs() {
		let logText = manager.exportToText()

		let dateFormatter = DateFormatter()
		dateFormatter.dateFormat = "yyyy-MM-dd-HHmmss"
		let timestamp = dateFormatter.string(from: Date())
		let fileName = "Ksign-Logs-\(timestamp).txt"

		let tempDir = FileManager.default.temporaryDirectory
		let fileURL = tempDir.appendingPathComponent(fileName)

		do {
			try logText.write(to: fileURL, atomically: true, encoding: .utf8)
			UIActivityViewController.show(activityItems: [fileURL])
		} catch {
			print("Error exporting logs: \(error.localizedDescription)")
		}
	}
}


