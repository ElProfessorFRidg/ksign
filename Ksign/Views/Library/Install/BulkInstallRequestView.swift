//
//  BulkInstallRequestView.swift
//  Ksign
//

import SwiftUI
import NimbleViews

/// Signed apps to install together. The apps are kept from the start: the
/// library's selection can change while the sheet is open.
struct BulkInstallRequest: Identifiable {
	let id = UUID()
	let apps: [Signed]
	/// Show the list first, everything selected (after bulk signing), instead
	/// of installing right away (the user just picked the apps).
	var asksFirst = false
}

struct BulkInstallRequestView: View {
	let request: BulkInstallRequest
	var onInstall: () -> Void
	
	@State private var _selected: Set<String>
	@State private var _installing: [Signed]
	
	init(request: BulkInstallRequest, onInstall: @escaping () -> Void = {}) {
		self.request = request
		self.onInstall = onInstall
		self.__selected = State(initialValue: Set(request.apps.compactMap(\.uuid)))
		self.__installing = State(initialValue: request.asksFirst ? [] : request.apps)
	}
	
	var body: some View {
		if _installing.isEmpty {
			_list
		} else {
			BulkInstallPreviewView(apps: _installing)
		}
	}
	
	private var _list: some View {
		NBNavigationView(.localized("Install"), displayMode: .inline) {
			List {
				NBSection(.localized("Signed Apps"), secondary: request.apps.count.description) {
					ForEach(request.apps, id: \.uuid) { app in
						_row(app)
					}
				}
			}
			.safeAreaInset(edge: .bottom) {
				Button {
					_installing = request.apps.filter { _isSelected($0) }
					onInstall()
				} label: {
					NBSheetButton(title: "\(String.localized("Install")) (\(_selected.count))")
				}
				.disabled(_selected.isEmpty)
				.opacity(_selected.isEmpty ? 0.5 : 1)
			}
			.toolbar {
				NBToolbarButton(role: .close)
			}
		}
	}
	
	private func _row(_ app: Signed) -> some View {
		Button {
			guard let uuid = app.uuid else { return }
			if _selected.remove(uuid) == nil { _selected.insert(uuid) }
		} label: {
			HStack(spacing: 9) {
				Image(systemName: _isSelected(app) ? "checkmark.circle.fill" : "circle")
					.foregroundColor(_isSelected(app) ? .accentColor : .secondary)
					.font(.title2)
				FRAppIconView(app: app, size: 44)
				NBTitleWithSubtitleView(
					title: app.name ?? .localized("Unknown"),
					subtitle: [app.version, app.identifier].compactMap { $0 }.joined(separator: " • "),
					linelimit: 1
				)
			}
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.accessibilityAddTraits(_isSelected(app) ? .isSelected : [])
	}
	
	private func _isSelected(_ app: Signed) -> Bool {
		_selected.contains(app.uuid ?? "")
	}
}
