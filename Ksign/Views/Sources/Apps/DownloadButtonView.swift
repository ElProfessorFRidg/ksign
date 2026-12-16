//
//  DownloadButtonView.swift
//  Feather
//
//  Created by samsam on 7/25/25.
//

import SwiftUI
import Combine
import AltSourceKit
import NimbleViews

struct DownloadButtonView: View {
	let app: ASRepository.App
	/// Adds a "⋯" button with every action (app page).
	var showsMenu: Bool = false
	@ObservedObject private var downloadManager = DownloadManager.shared
	// Installed, signed or downloaded already: Open / Install / Sign instead of Get.
	@ObservedObject private var presence = AppPresenceStore.shared
	// "Get" in one tap: signing after the download.
	@ObservedObject private var express = ExpressInstaller.shared

	@State private var downloadProgress: Double = 0
	@State private var cancellable: AnyCancellable?

	var body: some View {
		ZStack {
			if let currentDownload = downloadManager.getDownload(by: app.currentUniqueId) {
				ZStack {
					Circle()
						.trim(from: 0, to: downloadProgress)
						.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
						.rotationEffect(.degrees(-90))
						.frame(width: 31, height: 31)
						.animation(.smooth, value: downloadProgress)

					Image(systemName: downloadProgress >= 0.75 ? "archivebox" : "square.fill")
						.foregroundStyle(.tint)
						.font(.footnote).bold()
				}
				.onTapGesture {
					if downloadProgress <= 0.75 {
						downloadManager.cancelDownload(currentDownload)
					}
				}
				.compatTransition()
			} else if let stage = express.stage(of: app.id), stage != .downloading {
				HStack(spacing: 6) {
					ProgressView()
						.controlSize(.small)
					Text(stage == .signing ? String.localized("Signing") : String.localized("Waiting"))
						.font(.subheadline.bold())
						.foregroundStyle(.secondary)
						.lineLimit(1)
						.fixedSize()
				}
				.padding(.horizontal, 12)
				.padding(.vertical, 6)
				.background(Color(uiColor: .quaternarySystemFill))
				.clipShape(Capsule())
				.compatTransition()
			} else {
				let resolved = presence.resolve(app)
				let title = Self.title(for: resolved.action, isUpdate: resolved.isUpdate)
				HStack(spacing: 8) {
					Button {
						presence.perform(resolved.action, for: app)
					} label: {
						Text(title)
							.lineLimit(1)
							.fixedSize()
							.font(.headline.bold())
							.foregroundStyle(Color.accentColor)
							.padding(.horizontal, title.count > 8 ? 16 : 24)
							.padding(.vertical, 6)
							.background(Color(uiColor: .quaternarySystemFill))
							.clipShape(Capsule())
					}
					.buttonStyle(.borderless)
					.animation(.easeInOut(duration: 0.2), value: title)

					if showsMenu {
						Menu {
							ForEach(presence.menuItems(for: app)) { item in
								Button(item.title, systemImage: item.systemImage, action: item.action)
							}
						} label: {
							Image(systemName: "ellipsis")
								.font(.headline.bold())
								.foregroundStyle(Color.accentColor)
								.frame(width: 32, height: 32)
								.background(Color(uiColor: .quaternarySystemFill))
								.clipShape(Circle())
						}
						.accessibilityLabel(Text(.localized("More")))
					}
				}
				.compatTransition()
			}
		}
		.onAppear(perform: setupObserver)
		.onDisappear { cancellable?.cancel() }
		// Only this app's download matters: re-subscribe when it starts or ends,
		// not when any other download in the list changes.
		.onChange(of: downloadManager.getDownload(by: app.currentUniqueId).map(ObjectIdentifier.init)) { _ in
			setupObserver()
		}
		.animation(.easeInOut(duration: 0.3), value: downloadManager.getDownload(by: app.currentUniqueId) != nil)
	}

	static func title(for action: StoreAction, isUpdate: Bool) -> String {
		if isUpdate && action != .open { return .localized("Update") }
		switch action {
		case .open: return .localized("Open")
		case .install: return .localized("Install")
		case .sign: return .localized("Sign")
		case .get: return .localized("Get")
		}
	}

	private func setupObserver() {
		cancellable?.cancel()
		guard let download = downloadManager.getDownload(by: app.currentUniqueId) else {
			downloadProgress = 0
			return
		}
		downloadProgress = download.overallProgress

		let publisher = Publishers.CombineLatest(
			download.$progress,
			download.$unpackageProgress
		)

		cancellable = publisher.sink { _, _ in
			downloadProgress = download.overallProgress
		}
	}
}

/// Small mark on a store icon: installed and up to date, or update available.
struct PresenceBadgeView: View {
	let app: ASRepository.App
	@ObservedObject private var _presence = AppPresenceStore.shared

	var body: some View {
		let resolved = _presence.resolve(app)
		if resolved.action == .open {
			_badge("checkmark.circle.fill", color: .green)
				.accessibilityLabel(Text(.localized("Installed")))
		} else if resolved.isUpdate {
			_badge("arrow.up.circle.fill", color: .accentColor)
				.accessibilityLabel(Text(.localized("Update")))
		}
	}

	private func _badge(_ systemImage: String, color: Color) -> some View {
		Image(systemName: systemImage)
			.font(.system(size: 17, weight: .semibold))
			.symbolRenderingMode(.palette)
			.foregroundStyle(.white, color)
			.background(Circle().fill(Color(uiColor: .systemBackground)).padding(-1.5))
	}
}

/// "Installed 1.2" on the app page when the installed version is not the
/// one the source offers.
struct InstalledVersionLabel: View {
	let app: ASRepository.App
	@ObservedObject private var _presence = AppPresenceStore.shared

	var body: some View {
		if
			let installed = _presence.presence(for: app.id).installedVersion,
			!installed.isEmpty,
			installed != app.currentVersion
		{
			Text(verbatim: .localized("Installed %@", arguments: installed))
				.font(.caption)
				.foregroundStyle(.secondary)
		}
	}
}
