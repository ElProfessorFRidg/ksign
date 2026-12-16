//
//  UpdatesView.swift
//  Ksign
//
//  Installed apps that a source offers in a newer version.
//

import SwiftUI
import AltSourceKit

struct UpdatesView: View {
	@ObservedObject private var _presence = AppPresenceStore.shared

	var body: some View {
		List {
			ForEach(_presence.updates) { update in
				NavigationLink {
					SourceAppsDetailView(source: update.source, app: update.app)
				} label: {
					HStack(spacing: 2) {
						FRIconCellView(
							title: update.app.currentName,
							subtitle: "\(update.installedVersion) → \(update.app.currentVersion ?? "")",
							iconUrl: update.app.iconURL
						)
						DownloadButtonView(app: update.app)
					}
				}
			}
		}
		.navigationTitle(.localized("Updates"))
		.toolbar {
			if _presence.updates.count > 1 {
				ToolbarItem(placement: .topBarTrailing) {
					Button(.localized("Update All")) {
						_presence.updateAll()
					}
				}
			}
		}
		.overlay {
			if _presence.updates.isEmpty {
				if #available(iOS 17, *) {
					ContentUnavailableView(.localized("All Apps Up to Date"), systemImage: "checkmark.circle")
				} else {
					Text(.localized("All Apps Up to Date"))
						.foregroundStyle(.secondary)
				}
			}
		}
	}
}
