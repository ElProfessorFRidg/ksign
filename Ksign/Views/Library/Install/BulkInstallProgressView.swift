//
//  BulkInstallProgressView.swift
//  Ksign
//
//  Created by Nagata Asami on 27/1/26.
//

import SwiftUI
import NimbleViews
import IDeviceSwift
import OSLog

struct BulkInstallProgressView: View {
    var app: AppInfoPresentable
    @StateObject var viewModel = InstallerStatusViewModel()
    
    @AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
    @AppStorage("Feather.serverMethod") private var _serverMethod: Int = 1
    @StateObject var installer: ServerInstaller
    @State private var _isWebviewPresenting = false
    @State private var progressTask: Task<Void, Never>?
    
    init(app: AppInfoPresentable) {
        self.app = app
        let method = UserDefaults.standard.integer(forKey: "Feather.installationMethod")
        let viewModel = InstallerStatusViewModel(isIdevice: method == 1)
        self._viewModel = StateObject(wrappedValue: viewModel)
        self._installer = StateObject(wrappedValue: ServerInstaller(app: app, viewModel: viewModel))
    }
    
    var body: some View {
        VStack {
            InstallProgressView(app: app, viewModel: viewModel)
        }
        .sheet(isPresented: $_isWebviewPresenting) {
            SafariRepresentableView(url: installer.pageEndpoint).ignoresSafeArea()
        }
        .onReceive(viewModel.$status) { newStatus in
            if case .ready = newStatus {
                if _serverMethod == 0 {
                    UIApplication.open(installer.iTunesLink)
                } else if _serverMethod == 1 {
                    _isWebviewPresenting = true
                }
            }
            
            // From the first byte: iOS extracts the app while it downloads it,
            // so little is left to do (and to see) once everything is sent.
            switch newStatus {
            case .sendingPayload, .installing:
                if progressTask == nil {
                    progressTask = startInstallProgressPolling(
                        bundleID: app.identifier ?? "",
                        viewModel: viewModel
                    )
                }
            default:
                break
            }
            
            if case .sendingPayload = newStatus, _serverMethod == 1 {
                _isWebviewPresenting = false
            }
            
            if case .completed(.success) = newStatus {
                AppPresenceStore.shared.recordInstall(identifier: app.identifier, version: app.version)
            }
            
            switch newStatus {
            case .completed, .broken(_):
                progressTask?.cancel()
                progressTask = nil
                BackgroundAudioManager.shared.stop(for: installer.id.uuidString)
            default:
                break
            }
        }
        .onAppear(perform: _install)
        .onAppear {
            BackgroundAudioManager.shared.start(for: installer.id.uuidString)
        }
        .onDisappear {
            progressTask?.cancel()
            progressTask = nil
            BackgroundAudioManager.shared.stop(for: installer.id.uuidString)
        }
    }
    
    private func _install() {
        Task.detached {
            do {
                let handler = await ArchiveHandler(app: app, viewModel: viewModel)
                try await handler.move()
                
                let package = try await handler.installPackage()
                
                if await _installationMethod == 0 {
                    if let error = await installer.startError { throw error }
                    await MainActor.run {
                        installer.package = package
                        viewModel.status = .ready
                    }
                    
                    if case .installing = await viewModel.status {
                        let task = await startInstallProgressPolling(
                            bundleID: app.identifier ?? "",
                            viewModel: viewModel
                        )

                        await MainActor.run {
                            progressTask = task
                        }
                    }
                } else if await _installationMethod == 1 {
                    let proxy = await InstallationProxy(viewModel: viewModel)
                    try await proxy.install(size: package.size, read: package.read, suspend: app.identifier == Bundle.main.bundleIdentifier)
                }
                
            } catch {
                print("Install failed: \(error.localizedDescription)")
                await MainActor.run {
                    viewModel.status = .broken(error)
                    HeartbeatManager.shared.start(true)
                }
            }
        }
    }
    
    private func startInstallProgressPolling(
        bundleID: String,
        viewModel: InstallerStatusViewModel
    ) -> Task<Void, Never> {

        Task.detached(priority: .background) {
            var hasStarted = false
            var lastProgress = -1.0

            while !Task.isCancelled {
                let rawProgress = await UIApplication.installProgress(for: bundleID) ?? 0.0

                if rawProgress > 0 {
                    hasStarted = true
                }

                let progress = await hasStarted
                    ? _normalizeInstallProgress(rawProgress)
                    : 0.0

                if progress != lastProgress {
                    lastProgress = progress
                    Logger.misc.info("Install progress for \(bundleID): \(progress) - \(rawProgress)")
                    await MainActor.run {
                        viewModel.installProgress = progress
                    }
                }

                var isSent = false
                if case .installing = await viewModel.status { isSent = true }

                if hasStarted && isSent && rawProgress == 0 {
                    await MainActor.run {
                        viewModel.installProgress = 1.0
                        viewModel.status = .completed(.success(()))
                        print(viewModel.installProgress)
                    }
                    break
                }

                // Was 1 ms: a thousand XPC calls and main-thread hops a second.
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func _normalizeInstallProgress(_ rawProgress: Double) -> Double {
        min(1.0, max(0.0, (rawProgress - 0.6) / 0.3))
    }
}
