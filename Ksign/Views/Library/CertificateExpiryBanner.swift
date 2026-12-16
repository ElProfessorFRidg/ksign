//
//  CertificateExpiryBanner.swift
//  Ksign
//
//  Warns before the signing certificate expires (apps signed with it stop
//  opening) and offers to re-sign the apps that depend on an expiring one.
//

import SwiftUI
import CoreData
import UserNotifications
import NimbleExtensions

enum CertificateExpiry {
	/// Warn this long before the date.
	static let warningInterval: TimeInterval = 7 * 86400

	static func isExpiringSoon(_ certificate: CertificatePair?, now: Date = Date()) -> Bool {
		guard let expiration = certificate?.expiration else { return false }
		return expiration.timeIntervalSince(now) < warningInterval
	}

	/// The newest signed copy of each app whose certificate expires soon and
	/// is not `replacement`.
	static func appsToResign(_ apps: [Signed], replacement: CertificatePair?) -> [Signed] {
		var seen = Set<String>()
		var result: [Signed] = []
		for app in apps.sorted(by: { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }) {
			guard let id = app.identifier, seen.insert(id).inserted else { continue }
			guard let certificate = app.certificate, certificate != replacement, isExpiringSoon(certificate) else { continue }
			result.append(app)
		}
		return result
	}

	/// Notifications 3 days and 1 day before the selected certificate expires.
	/// Only when notifications are already allowed: never asks by itself.
	@MainActor
	static func scheduleReminders() {
		let request = NSFetchRequest<CertificatePair>(entityName: "CertificatePair")
		request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
		let certificates = (try? Storage.shared.context.fetch(request)) ?? []
		let index = UserDefaults.standard.integer(forKey: "feather.selectedCert")
		let certificate = certificates.indices.contains(index) ? certificates[index] : nil
		let name = certificate?.nickname ?? .localized("Certificate")
		let expiration = certificate?.expiration

		UNUserNotificationCenter.current().getNotificationSettings { settings in
			guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
			UNUserNotificationCenter.current().getPendingNotificationRequests { pending in
				// Not captured: the center is not Sendable.
				let center = UNUserNotificationCenter.current()
				let old = pending.map(\.identifier).filter { $0.hasPrefix("ksign.certificate.") }
				center.removePendingNotificationRequests(withIdentifiers: old)
				guard let expiration else { return }
				for days in [3, 1] {
					let fireDate = expiration.addingTimeInterval(-Double(days) * 86400)
					guard fireDate > Date() else { continue }
					let content = UNMutableNotificationContent()
					content.title = name
					content.body = .localized("Expires in %@", arguments: expiration.expirationInfo(from: fireDate).formatted)
					content.sound = .default
					let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireDate.timeIntervalSinceNow, repeats: false)
					center.add(UNNotificationRequest(identifier: "ksign.certificate.\(days)", content: content, trigger: trigger))
				}
			}
		}
	}
}

struct CertificateExpiryBanner: View {
	/// Opens bulk signing with these apps (the selected certificate is preset).
	var onResign: ([Signed]) -> Void

	@AppStorage("feather.selectedCert") private var _selectedIndex: Int = 0
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)]
	) private var _certificates: FetchedResults<CertificatePair>
	@FetchRequest(
		entity: Signed.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \Signed.date, ascending: false)]
	) private var _signedApps: FetchedResults<Signed>

	private var _selected: CertificatePair? {
		_certificates.indices.contains(_selectedIndex) ? _certificates[_selectedIndex] : nil
	}

	var body: some View {
		let selected = _selected
		if CertificateExpiry.isExpiringSoon(selected), let expiration = selected?.expiration {
			// The certificate used for signing is about to stop working.
			_banner(
				title: selected?.nickname ?? .localized("Certificate"),
				detail: expiration < Date()
					? .localized("Expired")
					: .localized("Expires in %@", arguments: expiration.expirationInfo().formatted),
				color: expiration < Date() ? .red : .orange
			) {
				NavigationLink(destination: CertificatesView()) {
					Text(.localized("Certificates"))
						.font(.subheadline.bold())
				}
			}
			.onAppear(perform: _askForReminders)
		} else {
			let apps = CertificateExpiry.appsToResign(Array(_signedApps), replacement: selected)
			if !apps.isEmpty {
				// The certificate is fine, but some apps were signed with an old one.
				_banner(
					title: .localized("%lld apps signed with an expiring certificate", arguments: apps.count),
					detail: selected?.nickname ?? "",
					color: .orange
				) {
					Button {
						onResign(apps)
					} label: {
						Text(.localized("Re-sign"))
							.font(.subheadline.bold())
					}
				}
			}
		}
	}

	private func _banner<Action: View>(
		title: String,
		detail: String,
		color: Color,
		@ViewBuilder action: () -> Action
	) -> some View {
		HStack(spacing: 10) {
			Image(systemName: "exclamationmark.triangle.fill")
				.foregroundStyle(color)
			VStack(alignment: .leading, spacing: 1) {
				Text(title)
					.font(.subheadline.weight(.semibold))
					.lineLimit(1)
				if !detail.isEmpty {
					Text(detail)
						.font(.caption)
						.foregroundStyle(.secondary)
						.lineLimit(1)
				}
			}
			Spacer(minLength: 8)
			action()
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 10)
		.background(
			RoundedRectangle(cornerRadius: 14, style: .continuous)
				.fill(Color(uiColor: .secondarySystemBackground))
		)
		.padding(.horizontal)
		.padding(.top, 6)
	}

	/// Asked here, when the warning is on screen, rather than at launch.
	private func _askForReminders() {
		UNUserNotificationCenter.current().getNotificationSettings { settings in
			guard settings.authorizationStatus == .notDetermined else {
				Task { @MainActor in CertificateExpiry.scheduleReminders() }
				return
			}
			UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
				if granted { Task { @MainActor in CertificateExpiry.scheduleReminders() } }
			}
		}
	}
}
