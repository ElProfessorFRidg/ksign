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
	/// Installed apps that a source offers in a newer version, by name.
	@Published private(set) var updates: [StoreUpdate] = []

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
	/// Every installed app, when LaunchServices can list them: one call
	/// instead of one per app, and the only way to find updates for apps
	/// installed without Ksign.
	private var _installedList: [String: String]?
	private var _listLoading = false
	private var _updatesScheduled = false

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
				guard let self else { return }
				self._reloadInstalledList()
				guard !self._probes.isEmpty || !self._failedOpens.isEmpty else { return }
				self._probes.removeAll()
				self._failedOpens.removeAll()
				self.revision &+= 1
			}
			.store(in: &_cancellables)

		NotificationCenter.default
			.publisher(for: UIApplication.willResignActiveNotification)
			.sink { [weak self] _ in
				self?._openWatch?.resigned = true
				QuickActions.refresh()
				CertificateExpiry.scheduleReminders()
			}
			.store(in: &_cancellables)

		// Updates follow the sources and what is installed.
		SourcesViewModel.shared.$revision
			.sink { [weak self] _ in self?._scheduleUpdates() }
			.store(in: &_cancellables)
		$revision
			.sink { [weak self] _ in self?._scheduleUpdates() }
			.store(in: &_cancellables)

		_reloadInstalledList()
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
			// Download, then sign and install on their own when that is on.
			if ExpressInstaller.isEnabled {
				ExpressInstaller.shared.start(app)
			} else if let url = app.currentDownloadUrl {
				_ = DownloadManager.shared.startDownload(from: url, id: app.currentUniqueId)
			}
		}
	}

	/// Download only, whatever the one-tap setting says.
	func download(_ app: ASRepository.App) {
		if let url = app.currentDownloadUrl {
			_ = DownloadManager.shared.startDownload(from: url, id: app.currentUniqueId)
		}
	}

	/// Updates every app in `updates`, one after the other for the installs.
	func updateAll() {
		for update in updates {
			let action = resolve(update.app).action
			// Already downloaded: sign in turn, like a one-tap Get.
			if action == .sign, ExpressInstaller.isEnabled, let imported = importedCopy(of: update.app.id) {
				ExpressInstaller.shared.sign(imported)
			} else {
				perform(action, for: update.app)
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
				self?.download(app)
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
		_installedList?[identifier] = version ?? ""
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
			self?.download(app)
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

		// A download started with one tap has been imported: sign it.
		let imported = (note.userInfo?[NSInsertedObjectsKey] as? Set<NSManagedObject>)?.compactMap { $0 as? Imported } ?? []
		if !imported.isEmpty {
			ExpressInstaller.shared.imported(imported)
		}
	}

	// MARK: Filters

	enum Filter: String, CaseIterable {
		case all, installed, updates, notDownloaded
	}

	/// For the store list filter. Never starts a lookup: a source can list
	/// 10,000 apps, so it only uses what is already known.
	func matches(_ filter: Filter, _ app: ASRepository.App) -> Bool {
		guard filter != .all else { return true }
		guard let id = app.id, !id.isEmpty else { return filter == .notDownloaded }
		let installed = _knownInstalledVersion(of: id)
		switch filter {
		case .all:
			return true
		case .installed:
			return installed != nil
		case .updates:
			guard let installed, !installed.isEmpty, let offered = app.currentVersion else { return false }
			return AppVersion.compare(offered, installed) == .orderedDescending
		case .notDownloaded:
			let index = _libraryIndex()
			return installed == nil && index.signed[id] == nil && index.imported[id] == nil
		}
	}

	private func _knownInstalledVersion(of bundleID: String) -> String? {
		if _failedOpens.contains(bundleID) { return nil }
		if let list = _installedList { return list[bundleID] }
		if case .installed(let version) = _probes[bundleID] { return version }
		if case .notInstalled = _probes[bundleID], _launchServicesSeesApps { return nil }
		return _records[bundleID]
	}

	// MARK: Updates

	private func _scheduleUpdates() {
		guard !_updatesScheduled else { return }
		_updatesScheduled = true
		// Sources load one by one at launch: compute once they settle.
		Task { @MainActor [weak self] in
			try? await Task.sleep(nanoseconds: 400_000_000)
			guard let self else { return }
			self._updatesScheduled = false
			self._computeUpdates()
		}
	}

	private func _computeUpdates() {
		var installed: [String: String] = [:]
		if let list = _installedList {
			installed = list
		} else {
			// Without the full list, only apps Ksign knows about: its installs
			// and the library (looked up one by one).
			let index = _libraryIndex()
			for id in Set(_records.keys).union(index.signed.keys).union(index.imported.keys) {
				if let version = _installedVersion(of: id) { installed[id] = version }
			}
		}
		let repositories = Array(SourcesViewModel.shared.sources.values)
		guard !installed.isEmpty, !repositories.isEmpty else {
			if !updates.isEmpty { updates = [] }
			return
		}
		Task.detached(priority: .utility) {
			var offers: [StoreUpdate] = []
			for repository in repositories {
				for app in repository.apps {
					guard let id = app.id, let version = installed[id] else { continue }
					offers.append(StoreUpdate(source: repository, app: app, installedVersion: version))
				}
			}
			let found = UpdateFinder.updates(installed: installed, offers: offers, id: { $0.app.id }, version: { $0.app.currentVersion })
				.sorted { $0.app.currentName.localizedStandardCompare($1.app.currentName) == .orderedAscending }
			await self._setUpdates(found)
		}
	}

	private func _setUpdates(_ found: [StoreUpdate]) {
		let key = { (list: [StoreUpdate]) in list.map { "\($0.id)@\($0.app.currentVersion ?? "")" } }
		guard key(found) != key(updates) else { return }
		updates = found
	}

	/// Reads every installed app in the background (one LaunchServices call).
	private func _reloadInstalledList() {
		guard !_listLoading else { return }
		_listLoading = true
		Task.detached(priority: .utility) {
			let list = autoreleasepool { InstalledAppLookup.allInstalled() }
			await self._setInstalledList(list)
		}
	}

	private func _setInstalledList(_ list: [String: String]?) {
		_listLoading = false
		guard let list else { return }
		if list != _installedList {
			_installedList = list
			revision &+= 1
		}
	}

	// MARK: Installed apps

	private func _installedVersion(of bundleID: String) -> String? {
		if _failedOpens.contains(bundleID) { return nil }
		if let list = _installedList { return list[bundleID] }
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

struct StoreUpdate: Identifiable {
	let source: ASRepository
	let app: ASRepository.App
	let installedVersion: String
	var id: String { app.id ?? app.currentUniqueId }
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

	/// Every installed app (bundle ID -> version), or nil when LaunchServices
	/// cannot list them from the sandbox (only Apple's or Ksign's own come back).
	static func allInstalled() -> [String: String]? {
		guard isReliable else { return nil }
		let listSelector = NSSelectorFromString("allInstalledApplications")
		guard
			let workspaceClass = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
			let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
			workspace.responds(to: listSelector),
			let proxies = workspace.perform(listSelector)?.takeUnretainedValue() as? [NSObject]
		else {
			return nil
		}
		var list: [String: String] = [:]
		for proxy in proxies {
			guard let id = _string(proxy, "bundleIdentifier") ?? _string(proxy, "applicationIdentifier") else { continue }
			list[id] = _string(proxy, "shortVersionString") ?? _string(proxy, "bundleVersion") ?? ""
		}
		let ownID = Bundle.main.bundleIdentifier
		guard list.keys.contains(where: { $0 != ownID && !$0.hasPrefix("com.apple.") }) else { return nil }
		return list
	}

	private static func _string(_ object: NSObject, _ key: String) -> String? {
		guard object.responds(to: NSSelectorFromString(key)) else { return nil }
		guard let value = object.value(forKey: key) as? String, !value.isEmpty else { return nil }
		return value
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

		return .installed(_string(proxy, "shortVersionString") ?? _string(proxy, "bundleVersion") ?? "")
	}
}
