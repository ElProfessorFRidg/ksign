//
//  InstallPreview.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import SwiftUI
import NimbleViews
import IDeviceSwift
import OSLog

// MARK: - View
struct InstallPreviewView: View {
	@Environment(\.dismiss) var dismiss
	
	// Sharing
	@AppStorage("Feather.useShareSheetForArchiving") private var _useShareSheet: Bool = false
	
	// Methods
    @AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@AppStorage("Feather.serverMethod") private var _serverMethod: Int = 1
	@State private var _isWebviewPresenting = false
    @State private var progressTask: Task<Void, Never>?
	@State private var _isInstalled = false
	
	var app: AppInfoPresentable
	@StateObject var viewModel: InstallerStatusViewModel
	@StateObject var installer: ServerInstaller
	@State var isSharing: Bool

	init(app: AppInfoPresentable, isSharing: Bool = false) {
		self.app = app
		self.isSharing = isSharing
        let method = UserDefaults.standard.integer(forKey: "Feather.installationMethod")
		let viewModel = InstallerStatusViewModel(isIdevice: method == 1)
		self._viewModel = StateObject(wrappedValue: viewModel)
		self._installer = StateObject(wrappedValue: ServerInstaller(app: app, viewModel: viewModel))
	}
	
	// MARK: Body
	var body: some View {
		ZStack {
			InstallProgressView(app: app, viewModel: viewModel)
			_status()
		}
		.overlay(alignment: .bottomTrailing) {
			if _isInstalled, let id = app.identifier {
				Button {
					dismiss()
					AppPresenceStore.shared.open(id) {}
				} label: {
					Text(.localized("Open"))
						.font(.headline.bold())
						.padding(.horizontal, 20)
						.padding(.vertical, 7)
						.background(Color(uiColor: .quaternarySystemFill))
						.clipShape(Capsule())
				}
				.padding()
				.transition(.scale.combined(with: .opacity))
			}
		}
		.animation(.snappy, value: _isInstalled)
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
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
            
            if case .completed(.success) = newStatus, !isSharing, !_isInstalled {
                AppPresenceStore.shared.recordInstall(identifier: app.identifier, version: app.version)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                _isInstalled = true
                // Update All: move on to the next app.
                if StorePresenter.shared.hasQueuedInstalls {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        dismiss()
                    }
                }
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
	
	@ViewBuilder
	private func _status() -> some View {
		Label(viewModel.statusLabel, systemImage: viewModel.statusImage)
			.monospacedDigit()
			.padding()
			.labelStyle(.titleAndIcon)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
			.animation(.smooth, value: viewModel.statusImage)
	}
	
	private func _install() {
        guard isSharing || app.identifier != Bundle.main.bundleIdentifier || _installationMethod == 1 else {
            UIAlertController.showAlertWithOk(
                title: .localized("Install"),
                message: .localized("You cannot update ‘%@‘ with itself, please use an alternative tool to update it.", arguments: Bundle.main.name)
            )
            return
        }

		Task.detached {
			do {
				let handler = await ArchiveHandler(app: app, viewModel: viewModel)
				try await handler.move()
				
				if await !isSharing {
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
                    }
                    else if await _installationMethod == 1 {
                        let handler = await InstallationProxy(viewModel: viewModel)
                        try await handler.install(size: package.size, read: package.read, suspend: app.identifier == Bundle.main.bundleIdentifier)
                    }
				} else {
					let package = try await handler.moveToArchive(handler.archive(), shouldOpen: !_useShareSheet)
					
					if await !_useShareSheet {
						await MainActor.run {
							dismiss()
						}
					} else {
						if let package {
							await MainActor.run {
								dismiss()
								UIActivityViewController.show(activityItems: [package])
							}
						}
					}
				}
			} catch {
                await progressTask?.cancel()
				await MainActor.run {
					UIAlertController.showAlertWithOk(
						title: .localized("Install"),
						message: error.localizedDescription,
						action: {
							HeartbeatManager.shared.start(true)
							dismiss()
						}
					)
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
