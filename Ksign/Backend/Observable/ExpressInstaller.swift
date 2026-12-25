//
//  ExpressInstaller.swift
//  Ksign
//
//  "Get" in one tap: download, then sign with the selected certificate and
//  the default signing options, then install.
//

import SwiftUI
import CoreData
import AltSourceKit

@MainActor
final class ExpressInstaller: ObservableObject {
	static let shared = ExpressInstaller()

	nonisolated static let enabledKey = "Ksign.expressInstall"
	nonisolated static var isEnabled: Bool {
		UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
	}

	enum Stage: Equatable {
		case downloading
		/// Downloaded, waiting for another app to finish signing.
		case waiting
		case signing
	}

	/// By bundle identifier.
	@Published private(set) var stages: [String: Stage] = [:]
	private var _startedAt: [String: Date] = [:]
	private var _queue: [(app: Imported, id: String)] = []
	private var _isSigning = false

	func stage(of bundleID: String?) -> Stage? {
		bundleID.flatMap { stages[$0] }
	}

	func start(_ app: ASRepository.App) {
		guard let url = app.currentDownloadUrl else { return }
		if let id = app.id, !id.isEmpty {
			stages[id] = .downloading
			_startedAt[id] = Date()
		}
		_ = DownloadManager.shared.startDownload(from: url, id: app.currentUniqueId)
	}

	/// Called when apps are imported (a finished download ends up here).
	func imported(_ apps: [Imported]) {
		for app in apps {
			guard
				let id = app.identifier,
				stages[id] == .downloading,
				let started = _startedAt[id],
				Date().timeIntervalSince(started) < 3 * 3600
			else { continue }
			stages[id] = .waiting
			_queue.append((app, id))
		}
		_signNext()
	}

	/// Signs an app already in the library with the same defaults, then
	/// installs it.
	func sign(_ app: Imported) {
		guard let id = app.identifier, !id.isEmpty, stages[id] == nil else { return }
		stages[id] = .waiting
		_queue.append((app, id))
		_signNext()
	}

	/// One signing at a time: signing is CPU and disk bound.
	private func _signNext() {
		guard !_isSigning, !_queue.isEmpty else { return }
		let (app, id) = _queue.removeFirst()
		_startedAt[id] = nil
		guard !app.isDeleted, app.managedObjectContext != nil else {
			stages[id] = nil
			_signNext()
			return
		}
		guard let certificate = Self.defaultCertificate() else {
			// No usable certificate: the signing screen lets the user pick or
			// add one. The other downloads stay in the library ("Sign").
			for item in _queue { stages[item.id] = nil }
			_queue.removeAll()
			stages[id] = nil
			StorePresenter.shared.sign(app)
			return
		}

		_isSigning = true
		stages[id] = .signing
		let options = OptionsManager.shared.options
		let taskID = "sign_\(app.uuid ?? id)"
		if #available(iOS 26.0, *) {
			BackgroundTaskManager.shared.startTask(for: taskID, title: app.name ?? id, subtitle: .localized("Signing"))
		}
		FR.signPackageFile(app, using: options, icon: nil, certificate: certificate) { [weak self] result in
			var failure: Error?
			if case .failure(let error) = result { failure = error }
			if #available(iOS 26.0, *) {
				BackgroundTaskManager.shared.stopTask(for: taskID, success: failure == nil)
			}
			guard let self else { return }
			self._isSigning = false
			self.stages[id] = nil
			if let failure {
				UIAlertController.showAlertWithOk(title: .localized("Signing"), message: failure.localizedDescription)
			} else {
				if options.removeApp { Storage.shared.deleteApp(for: app) }
				StorePresenter.shared.installLatestSigned(identifier: id)
			}
			self._signNext()
		}
	}

	/// The certificate selected in Settings, if it can still sign.
	static func defaultCertificate() -> CertificatePair? {
		let request = NSFetchRequest<CertificatePair>(entityName: "CertificatePair")
		request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
		let certificates = (try? Storage.shared.context.fetch(request)) ?? []
		let index = UserDefaults.standard.integer(forKey: "feather.selectedCert")
		guard certificates.indices.contains(index) else { return nil }
		let certificate = certificates[index]
		if certificate.revoked { return nil }
		if let expiration = certificate.expiration, expiration < Date() { return nil }
		return certificate
	}
}
