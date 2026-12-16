//
//  StorePresenter.swift
//  Ksign
//
//  Install and signing screens opened from the store, the updates list and
//  the Home Screen quick actions. Shown from the root of the app so they do
//  not depend on the Library tab being loaded.
//

import SwiftUI
import CoreData

@MainActor
final class StorePresenter: ObservableObject {
	static let shared = StorePresenter()

	@Published var installing: AnyApp?
	@Published var signing: AnyApp?
	@Published var showsUpdates = false
	/// The deepest screen that can present (the updates sheet sits on the root).
	@Published var activeLevel = 0

	/// Screens waiting for the current one to close (Update All, one-tap
	/// installs finishing while another screen is open).
	private var _queue: [AnyApp] = []
	var hasQueuedInstalls: Bool { !_queue.isEmpty }

	func install(_ app: AppInfoPresentable) {
		_present(AnyApp(base: app))
	}

	func sign(_ app: AppInfoPresentable) {
		_present(AnyApp(base: app, signAndInstall: true))
	}

	private func _present(_ item: AnyApp) {
		let shown = [installing, signing].compactMap { $0 }
		if shown.isEmpty {
			_show(item)
			return
		}
		// A second tap on the same app is not a second request.
		if let id = item.base.uuid, (shown + _queue).contains(where: { $0.base.uuid == id && $0.signAndInstall == item.signAndInstall }) {
			return
		}
		_queue.append(item)
	}

	private func _show(_ item: AnyApp) {
		if item.signAndInstall {
			signing = item
		} else {
			installing = item
		}
	}

	/// After a sheet closed: the next queued screen, if any.
	func presentationDidClose() {
		guard !_queue.isEmpty else { return }
		Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 400_000_000)
			guard let self, self.installing == nil, self.signing == nil, !self._queue.isEmpty else { return }
			self._show(self._queue.removeFirst())
		}
	}

	/// Installs the newest signed copy of `identifier` (or the newest of all,
	/// when signing changed the bundle ID).
	func installLatestSigned(identifier: String? = nil) {
		guard let latest = Self.latestSigned(identifier: identifier) else { return }
		// Let the signing screen finish closing first.
		Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 500_000_000)
			self?.install(latest)
		}
	}

	static func latestSigned(identifier: String? = nil) -> Signed? {
		let request = NSFetchRequest<Signed>(entityName: "Signed")
		request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
		request.fetchLimit = 1
		if let identifier, !identifier.isEmpty {
			request.predicate = NSPredicate(format: "identifier == %@", identifier)
			if let match = (try? Storage.shared.context.fetch(request))?.first { return match }
			request.predicate = nil
		}
		return (try? Storage.shared.context.fetch(request))?.first
	}
}

/// Attach once at the root (level 0). The updates sheet adds level 1, so that
/// installs started from it present above it.
struct StorePresenterHost: ViewModifier {
	var level = 0
	@ObservedObject private var _presenter = StorePresenter.shared

	func body(content: Content) -> some View {
		content
			.sheet(item: _binding(\.installing), onDismiss: { StorePresenter.shared.presentationDidClose() }) { app in
				InstallPreviewView(app: app.base, isSharing: false)
					.presentationDetents([.height(200)])
					.presentationDragIndicator(.visible)
			}
			.fullScreenCover(item: _binding(\.signing), onDismiss: { StorePresenter.shared.presentationDidClose() }) { app in
				SigningView(app: app.base, signAndInstall: true) {
					StorePresenter.shared.installLatestSigned(identifier: app.base.identifier)
				}
			}
			.background {
				if level == 0 {
					Color.clear
						.sheet(isPresented: $_presenter.showsUpdates) {
							NavigationStack {
								UpdatesView()
							}
							.modifier(StorePresenterHost(level: 1))
							.onAppear { StorePresenter.shared.activeLevel = 1 }
							.onDisappear { StorePresenter.shared.activeLevel = 0 }
						}
				}
			}
	}

	private func _binding(_ keyPath: ReferenceWritableKeyPath<StorePresenter, AnyApp?>) -> Binding<AnyApp?> {
		Binding(
			get: { _presenter.activeLevel == level ? _presenter[keyPath: keyPath] : nil },
			set: { _presenter[keyPath: keyPath] = $0 }
		)
	}
}

// MARK: - Home Screen quick actions

enum QuickActions {
	static let updatesType = "ksign.updates"
	static let installLatestType = "ksign.installLatest"

	/// Called when Ksign goes to the background, as Apple recommends.
	@MainActor
	static func refresh() {
		var items: [UIApplicationShortcutItem] = []
		let count = AppPresenceStore.shared.updates.count
		if count > 0 {
			items.append(UIApplicationShortcutItem(
				type: updatesType,
				localizedTitle: .localized("Updates"),
				localizedSubtitle: String(count),
				icon: UIApplicationShortcutIcon(systemImageName: "arrow.down.app"),
				userInfo: nil
			))
		}
		if let latest = StorePresenter.latestSigned(), let name = latest.name {
			items.append(UIApplicationShortcutItem(
				type: installLatestType,
				localizedTitle: .localized("Install %@", arguments: name),
				localizedSubtitle: latest.version,
				icon: UIApplicationShortcutIcon(systemImageName: "square.and.arrow.down"),
				userInfo: nil
			))
		}
		UIApplication.shared.shortcutItems = items
	}

	@MainActor
	@discardableResult
	static func handle(_ item: UIApplicationShortcutItem) -> Bool {
		switch item.type {
		case updatesType:
			StorePresenter.shared.showsUpdates = true
		case installLatestType:
			StorePresenter.shared.installLatestSigned()
		default:
			return false
		}
		return true
	}
}

/// Receives quick actions while Ksign is running (SwiftUI does not forward them).
@MainActor
final class QuickActionSceneDelegate: NSObject, UIWindowSceneDelegate {
	func windowScene(
		_ windowScene: UIWindowScene,
		performActionFor shortcutItem: UIApplicationShortcutItem,
		completionHandler: @escaping (Bool) -> Void
	) {
		completionHandler(QuickActions.handle(shortcutItem))
	}
}
