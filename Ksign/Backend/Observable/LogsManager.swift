//
//  LogsManager.swift
//  Ksign
//
//  Created by Nagata Asami on 8/10/25.
//

import Foundation
import SwiftUI

final class LogsManager: ObservableObject {
	static let shared = LogsManager()

	@Published var entries: [LogEntry] = []
#if DEBUG
    @Published var isCapturing: Bool = false
#else
    @Published var isCapturing: Bool = true
#endif

	private var _stdoutPipe: Pipe?
	/// The real stdout and stderr, put back when capture stops.
	private var _originalStdout: Int32 = -1
	private var _originalStderr: Int32 = -1

	private init() { }

	/// Sends stdout and stderr (where Swift writes its fatal errors) to a pipe
	/// read here, shown in Logs and written to the session log on disk.
	func startCapture() {
		if _stdoutPipe != nil { return }
		isCapturing = true

		let pipe = Pipe()
		_stdoutPipe = pipe
		if _originalStdout < 0 { _originalStdout = dup(STDOUT_FILENO) }
		if _originalStderr < 0 { _originalStderr = dup(STDERR_FILENO) }
		fflush(stdout)
		fflush(stderr)
		dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
		dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
		// A pipe makes stdout fully buffered: lines waited in a 4 KB buffer
		// and were lost in a crash. Line by line, they reach the pipe at once.
		setvbuf(stdout, nil, _IOLBF, 0)
		ks_crashlog_set_pipe(pipe.fileHandleForReading.fileDescriptor)

		_setupReadHandler(for: pipe)
	}

	/// Puts stdout and stderr back before letting the pipe go: writing to a
	/// pipe nobody reads used to end the app (SIGPIPE) at the next print.
	func stopCapture() {
		ks_crashlog_set_pipe(-1)
		fflush(stdout)
		fflush(stderr)
		if _originalStdout >= 0 { dup2(_originalStdout, STDOUT_FILENO) }
		if _originalStderr >= 0 { dup2(_originalStderr, STDERR_FILENO) }
		_stdoutPipe?.fileHandleForReading.readabilityHandler = nil

		_stdoutPipe = nil
		isCapturing = false
	}

	func clear() {
		DispatchQueue.main.async { self.entries.removeAll() }
	}

	func exportToText() -> String {
		let exportDateFormatter = DateFormatter()
		exportDateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
		let exportTimestamp = exportDateFormatter.string(from: Date())

		var logText = "Ksign Logs Export\n"
		logText += "Exported: \(exportTimestamp)\n"
		logText += "Total entries: \(entries.count)\n"
		logText += String(repeating: "=", count: 30) + "\n\n"

		for entry in entries {
			logText += "\(entry.message)\n"
		}

		return logText
	}

	private func _setupReadHandler(for pipe: Pipe?) {
		guard let pipe else { return }
		pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
			guard let self else { return }
			
            let data = handle.availableData
			guard !data.isEmpty else { return }
			CrashLog.shared.write(data)
			let text = String(decoding: data, as: UTF8.self)

			let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
			guard !lines.isEmpty else { return }
            
			DispatchQueue.main.async {
				for line in lines { self.entries.append(LogEntry(message: line)) }
			}
		}
	}
}


