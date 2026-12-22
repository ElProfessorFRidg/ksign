//
//  BackgroundTaskManager.swift
//  Feather
//
//  Created by Nagata Asami on 4/1/26.
//

import Foundation
import BackgroundTasks
import CryptoKit

@available(iOS 26.0, *)
class BackgroundTaskManager: ObservableObject {
    static let shared = BackgroundTaskManager()
    
    private let baseId = "\(Bundle.main.bundleIdentifier ?? "ksign").userTask"
    
    // Everything here is used on the main thread only, including what iOS
    // calls: it used its own threads, while progress changed the same lists.
    private var activeTasks: [String: BGContinuedProcessingTask] = [:]
    private var registeredTasks: Set<String> = []
    /// Work still going on. iOS can start a queued task after its work ended.
    private var _running: Set<String> = []
    
    func startTask(for downloadId: String, filename: String) {
        startTask(for: downloadId, title: filename, subtitle: .localized("Downloading"))
    }
    
    /// System progress (Live Activity) for work the user is waiting on:
    /// downloads, signing, preparing an install.
    func startTask(for downloadId: String, title: String, subtitle: String) {
        let taskIdentifier = _identifier(for: downloadId)
        _running.insert(taskIdentifier)
        
        if !registeredTasks.contains(taskIdentifier) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: .main) { [weak self] task in
                guard let self, let task = task as? BGContinuedProcessingTask else { return }
                guard self._running.contains(taskIdentifier) else {
                    task.setTaskCompleted(success: true)
                    return
                }
                self.activeTasks[taskIdentifier] = task
                
                task.expirationHandler = {
                    DispatchQueue.main.async {
                        // Ends the task too when it is a download.
                        if let download = DownloadManager.shared.getDownload(by: downloadId) {
                            DownloadManager.shared.cancelDownload(download)
                        }
                        self.stopTask(for: downloadId, success: false)
                    }
                }
            }
            registeredTasks.insert(taskIdentifier)
        }
        
        let request = BGContinuedProcessingTaskRequest(identifier: taskIdentifier, title: title, subtitle: subtitle)
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print(error)
        }
    }
    
    func updateProgress(for downloadId: String, progress: Double) {
        guard let task = activeTasks[_identifier(for: downloadId)] else { return }
        let percent = progress.isFinite ? Int64(min(max(progress, 0), 1) * 100) : 0
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = percent
        
        task.updateTitle(task.title, subtitle: "\(percent)%")
        
        if percent == 100 {
            stopTask(for: downloadId, success: true)
        }
    }
    
    func stopTask(for downloadId: String, success: Bool) {
        let taskIdentifier = _identifier(for: downloadId)
        _running.remove(taskIdentifier)
        activeTasks.removeValue(forKey: taskIdentifier)?.setTaskCompleted(success: success)
    }
    
    private func _identifier(for downloadId: String) -> String {
        "\(baseId).\(downloadId.md5)"
    }
}

extension String {
    var md5: String {
        Insecure.MD5.hash(data: Data(self.utf8)).map { String(format: "%02hhx", $0) }.joined()
    }
}
