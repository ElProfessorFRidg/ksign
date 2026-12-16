//
//  AppPresenceStore.swift
//  Ksign
//
//  Which source apps are already installed, signed or downloaded, by bundle
//  identifier, so the store shows Open / Install / Sign instead of Get.
//

import SwiftUI
import CoreData
import Combine
import AltSourceKit
import NimbleExtensions

@MainActor
final class AppPresenceStore: ObservableObject {
	static let shared = AppPresenceStore()

	/// Bumped when anything a store button depends on changes.
	@Published private(set) var revision = 0

	// Library copies by bundle identifier, rebuilt after Core Data changes.
	private var _index: (signed: [String: Signed], imported: [String: Imported])?

	// What LaunchServices said, by bundle identifier.
	private enum Probe { case installed(String), notInstalled, unknown }
	private var _probes: [String: Probe] = [:]
	private var _queued: [String] = []
	private var _probeScheduled = false
	/// LaunchServices answers "not installed" for everything when the sandbox
	/// hides other apps. Its "no" is only trusted once it has said "yes" for
	/// an app that is not ours.
	private var _launchServicesSeesApps = false

	/// Apps Ksign installed itself: bundle identifier -> version.
	private var _records: [String: String]
	private static let _recordsKey = "Ksign.installedApps"

	/// Apps that did not open: treated as not installed until reinstalled or
	/// until Ksign comes back to the foreground.
	private var _failedOpens: Set<String> = []
	private var _openWatch: (id: String, resigned: Bool)?

	private var _cancellables = Set<AnyCancellable>()

	private init() {
		_records = UserDefaults.standard.dictionary(forKey: Self._recordsKey) as? [String: String] ?? [:]

		NotificationCenter.default
			.publisher(for: .NSManagedObjectContextObjectsDidChange, object: Storage.shared.context)
			.sink { [weak self] note in self?._contextChanged(note) }
			.store(in: &_cancellables)

		// Apps may have been installed or deleted while Ksign was away.
		NotificationCenter.default
			.publisher(for: UIApplication.willEnterForegroundNotification)
			.sink { [weak self] _ in
				guard let self, !self._probes.isEmpty || !self._failedOpens.isEmpty else { return }
				self._probes.removeAll()
				self._failedOpens.removeAll()
				self.revision &+= 1
			}
			.store(in: &_cancellables)

		NotificationCenter.default
			.publisher(for: UIApplication.willResignActiveNotification)
			.sink { [weak self] _ in self?._openWatch?.resigned = true }
			.store(in: &_cancellables)
	}

	// MARK: Reading

	func presence(for bundleID: String?) -> StorePresence {
		guard let bundleID, !bundleID.isEmpty else { return .none }
		let index = _libraryIndex()
		return StorePresence(
			installedVersion: _installedVersion(of: bundleID),
			signedVersion: index.signed[bundleID]?.version,
			importedVersion: index.imported[bundleID]?.version
		)
	}

	func resolve(_ app: ASRepository.App) -> (action: StoreAction, isUpdate: Bool) {
		StoreAction.resolve(sourceVersion: app.currentVersion, presence: presence(for: app.id))
	}

	func signedCopy(of bundleID: String?) -> Signed? {
		bundleID.flatMap { _libraryIndex().signed[$0] }
	}

	func importedCopy(of bundleID: String?) -> Imported? {
		bundleID.flatMap { _libraryIndex().imported[$0] }
	}

	// MARK: Actions

	/// Runs the store button's action for a source app.
	func perform(_ action: StoreAction, for app: ASRepository.App) {
		switch action {
		case .open:
			guard let id = app.id else { return }
			open(id) { [weak self] in self?._offerAlternatives(for: app) }
		case .install:
			if let signed = signedCopy(of: app.id) {
				StorePresenter.shared.install(signed)
			}
		case .sign:
			if let imported = importedCopy(of: app.id) {
				StorePresenter.shared.sign(imported)
			}
		case .get:
			if let url = app.currentDownloadUrl {
				_ = DownloadManager.shared.startDownload(from: url, id: app.currentUniqueId)
			}
		}
	}

	/// Every action for a source app, for the "⋯" button and the long-press menu.
	func menuItems(for app: ASRepository.App) -> [StoreMenuItem] {
		let state = presence(for: app.id)
		let current = app.currentVersion
		// "Install (1.1)" when the copy is not the version the source offers.
		func titled(_ title: String, _ version: String?) -> String {
			guard let version, !version.isEmpty, let current, AppVersion.compare(version, current) != .orderedSame else { return title }
			return "\(title) (\(version))"
		}

		var items: [StoreMenuItem] = []
		if app.id != nil, state.installedVersion != nil {
			items.append(StoreMenuItem(id: "open", title: .localized("Open"), systemImage: "arrow.up.forward.app") { [weak self] in
				self?.perform(.open, for: app)
			})
		}
		if let signed = signedCopy(of: app.id) {
			items.append(StoreMenuItem(id: "install", title: titled(.localized("Install"), signed.version), systemImage: "square.and.arrow.down") {
				StorePresenter.shared.install(signed)
			})
		}
		if let imported = importedCopy(of: app.id) {
			items.append(StoreMenuItem(id: "sign", title: titled(.localized("Sign & Install"), imported.version), systemImage: "signature") {
				StorePresenter.shared.sign(imported)
			})
		}
		if app.currentDownloadUrl != nil {
			let hasCopy = state.installedVersion != nil || state.signedVersion != nil || state.importedVersion != nil
			items.append(StoreMenuItem(id: "download", title: hasCopy ? .localized("Download Again") : .localized("Download"), systemImage: "arrow.down.circle") { [weak self] in
				self?.perform(.get, for: app)
			})
		}
		if let id = app.id {
			items.append(StoreMenuItem(id: "copy", title: .localized("Copy Identifier"), systemImage: "doc.on.doc") {
				UIPasteboard.general.string = id
			})
		}
		return items
	}

	/// Opens an installed app. `onFailure` runs when it does not open: not
	/// installed, or iOS refused to launch it (expired or revoked signature).
	func open(_ bundleID: String, onFailure: @escaping () -> Void) {
		// It already failed since Ksign came to the foreground: go straight to
		// the alternatives.
		if _failedOpens.contains(bundleID) {
			onFailure()
			return
		}
		guard UIApplication.openApp(with: bundleID) else {
			_openFailed(bundleID)
			onFailure()
			return
		}
		// An app that opens sends Ksign to the background within a moment.
		_openWatch = (bundleID, false)
		Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 2_000_000_000)
			guard let self, let watch = self._openWatch, watch.id == bundleID else { return }
			self._openWatch = nil
			guard !watch.resigned, UIApplication.shared.applicationState == .active else { return }
			self._openFailed(bundleID)
			onFailure()
		}
	}

	/// Called when an install finished.
	func recordInstall(identifier: String?, version: String?) {
		guard let identifier, !identifier.isEmpty else { return }
		_records[identifier] = version ?? ""
		UserDefaults.standard.set(_records, forKey: Self._recordsKey)
		_failedOpens.remove(identifier)
		_probes[identifier] = nil
		revision &+= 1
	}

	private func _openFailed(_ bundleID: String) {
		_failedOpens.insert(bundleID)
		if _records.removeValue(forKey: bundleID) != nil {
			UserDefaults.standard.set(_records, forKey: Self._recordsKey)
		}
		revision &+= 1
	}

	private func _offerAlternatives(for app: ASRepository.App) {
		var actions: [UIAlertAction] = []
		let resolved = resolve(app)
		if resolved.action != .get {
			let title: String = resolved.action == .sign ? .localized("Sign & Install") : .localized("Install")
			actions.append(UIAlertAction(title: title, style: .default) { [weak self] _ in
				self?.perform(resolved.action, for: app)
			})
		}
		actions.append(UIAlertAction(title: .localized("Download"), style: .default) { [weak self] _ in
			self?.perform(.get, for: app)
		})
		UIAlertController.showAlertWithCancel(
			title: .localized("Couldn't open ‘%@’", arguments: app.currentName),
			message: nil,
			actions: actions
		)
	}

	// MARK: Library index

	private func _libraryIndex() -> (signed: [String: Signed], imported: [String: Imported]) {
		if let index = _index { return index }
		let context = Storage.shared.context
		let now = Date()

		var signed: [String: Signed] = [:]
		for app in (try? context.fetch(NSFetchRequest<Signed>(entityName: "Signed"))) ?? [] {
			guard let id = app.identifier, !id.isEmpty else { continue }
			// A copy signed with an expired certificate will not install.
			if let expiration = app.certificate?.expiration, expiration < now { continue }
			if let current = signed[id], !Self._isBetter(app, than: current) { continue }
			signed[id] = app
		}

		var imported: [String: Imported] = [:]
		for app in (try? context.fetch(NSFetchRequest<Imported>(entityName: "Imported"))) ?? [] {
			guard let id = app.identifier, !id.isEmpty else { continue }
			if let current = imported[id], !Self._isBetter(app, than: current) { continue }
			imported[id] = app
		}

		let index = (signed: signed, imported: imported)
		_index = index
		return index
	}

	/// Highest version first, then the most recent.
	private static func _isBetter(_ app: AppInfoPresentable, than other: AppInfoPresentable) -> Bool {
		switch AppVersion.compare(app.version ?? "", other.version ?? "") {
		case .orderedDescending: return true
		case .orderedAscending: return false
		case .orderedSame: return (app.date ?? .distantPast) > (other.date ?? .distantPast)
		}
	}

	private func _contextChanged(_ note: Notification) {
		let keys = [NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey, NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
		let touchesApps = keys.contains { key in
			(note.userInfo?[key] as? Set<NSManagedObject>)?.contains { $0 is Signed || $0 is Imported || $0 is CertificatePair } == true
		} || note.userInfo?[NSInvalidatedAllObjectsKey] != nil
		guard touchesApps else { return }
		_index = nil
		revision &+= 1
	}

	// MARK: Installed apps

	private func _installedVersion(of bundleID: String) -> String? {
		if _failedOpens.contains(bundleID) { return nil }
		switch _probes[bundleID] {
		case .installed(let version):
			return version
		case .notInstalled:
			return _launchServicesSeesApps ? nil : _records[bundleID]
		case .unknown:
			return _records[bundleID]
		case nil:
			_queueProbe(bundleID)
			return _records[bundleID]
		}
	}

	/// Lookups are batched off the main thread: each one is an XPC call.
	private func _queueProbe(_ bundleID: String) {
		_probes[bundleID] = .unknown
		_queued.append(bundleID)
		guard !_probeScheduled else { return }
		_probeScheduled = true
		// Runs after the current layout pass, with every row that asked during it.
		Task { @MainActor [weak self] in
			guard let self else { return }
			let ids = self._queued
			self._queued.removeAll()
			self._probeScheduled = false
			Task.detached(priority: .utility) {
				let results = ids.map { id in (id, autoreleasepool { InstalledAppLookup.state(of: id) }) }
				await self._apply(results)
			}
		}
	}

	private func _apply(_ results: [(String, InstalledAppLookup.State)]) {
		var changed = false
		let ownID = Bundle.main.bundleIdentifier
		for (id, state) in results {
			let probe: Probe
			switch state {
			case .installed(let version):
				probe = .installed(version)
				if !_launchServicesSeesApps, id != ownID, !id.hasPrefix("com.apple.") {
					_launchServicesSeesApps = true
					changed = true
				}
			case .notInstalled:
				probe = .notInstalled
			case .unavailable:
				probe = .unknown
			}
			if case .installed = probe { changed = true }
			if case .notInstalled = probe, _records[id] != nil { changed = true }
			_probes[id] = probe
		}
		if changed { revision &+= 1 }
	}
}

struct StoreMenuItem: Identifiable {
	let id: String
	let title: String
	let systemImage: String
	let action: () -> Void
}

// MARK: - LaunchServices

/// Reads `LSApplicationProxy` (private) defensively: every selector is checked
/// first, and a missing one gives `.unavailable` instead of a crash.
enum InstalledAppLookup {
	enum State: Equatable {
		case installed(String)
		case notInstalled
		case unavailable
	}

	static func state(of bundleID: String) -> State {
		guard isReliable else { return .unavailable }
		return _rawState(of: bundleID)
	}

	/// An identifier that cannot exist must read as not installed, or every
	/// answer is ignored (a store full of "Open" would be worse than none).
	private static let isReliable: Bool = autoreleasepool {
		_rawState(of: "invalid.ksign.probe.\(UUID().uuidString)") == .notInstalled
	}

	private static func _rawState(of bundleID: String) -> State {
		let proxySelector = NSSelectorFromString("applicationProxyForIdentifier:")
		guard
			let proxyClass = NSClassFromString("LSApplicationProxy") as? NSObject.Type,
			proxyClass.responds(to: proxySelector),
			let proxy = proxyClass.perform(proxySelector, with: bundleID)?.takeUnretainedValue() as? NSObject
		else {
			return .unavailable
		}

		let installed: Bool
		if
			proxy.responds(to: NSSelectorFromString("appState")),
			let appState = proxy.value(forKey: "appState") as? NSObject,
			appState.responds(to: NSSelectorFromString("isInstalled"))
		{
			installed = (appState.value(forKey: "isInstalled") as? Bool) ?? false
		} else if proxy.responds(to: NSSelectorFromString("isInstalled")) {
			installed = (proxy.value(forKey: "isInstalled") as? Bool) ?? false
		} else {
			return .unavailable
		}
		guard installed else { return .notInstalled }

		for key in ["shortVersionString", "bundleVersion"] where proxy.responds(to: NSSelectorFromString(key)) {
			if let version = proxy.value(forKey: key) as? String, !version.isEmpty {
				return .installed(version)
			}
		}
		return .installed("")
	}
}

// MARK: - Presenting from the store

/// Install and signing screens opened from the store, shown from the root of
/// the app so they do not depend on the Library tab being loaded.
@MainActor
final class StorePresenter: ObservableObject {
	static let shared = StorePresenter()

	@Published var installing: AnyApp?
	@Published var signing: AnyApp?

	func install(_ app: AppInfoPresentable) {
		installing = AnyApp(base: app)
	}

	func sign(_ app: AppInfoPresentable) {
		signing = AnyApp(base: app, signAndInstall: true)
	}

	/// After signing from the store: install the copy that was just made.
	func installLatestSigned() {
		let request = NSFetchRequest<Signed>(entityName: "Signed")
		request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
		request.fetchLimit = 1
		guard let latest = (try? Storage.shared.context.fetch(request))?.first else { return }
		// Let the signing screen finish closing first.
		Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 500_000_000)
			self?.install(latest)
		}
	}
}

struct StorePresenterHost: ViewModifier {
	@ObservedObject private var _presenter = StorePresenter.shared

	func body(content: Content) -> some View {
		content
			.sheet(item: $_presenter.installing) { app in
				InstallPreviewView(app: app.base, isSharing: false)
					.presentationDetents([.height(200)])
					.presentationDragIndicator(.visible)
			}
			.fullScreenCover(item: $_presenter.signing) { app in
				SigningView(app: app.base, signAndInstall: true) {
					StorePresenter.shared.installLatestSigned()
				}
			}
	}
}
