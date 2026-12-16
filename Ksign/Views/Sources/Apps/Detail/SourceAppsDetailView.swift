//
//  SourceAppsDetailView.swift
//  Feather
//
//  Created by samsam on 7/25/25.
//

import SwiftUI
import Combine
import AltSourceKit
import NimbleViews
import NukeUI
import Nuke

// MARK: - SourceAppsDetailView
struct SourceAppsDetailView: View {
	// The download button observes downloads itself: observing them here
	// rebuilt the whole page on every progress change of any download.
	@State private var _isScreenshotPreviewPresented: Bool = false
	@State private var _selectedScreenshotIndex: Int = 0
	@StateObject private var _itunes = ITunesLoader()
	/// App Store data shown on the page, set once (see `_loadStoreInfo`), so
	/// sections never appear late and push the page down.
	@State private var _store: ITunesApp?
	@State private var _reviews: [ITunesReview] = []
	@State private var _settled = false
	
	var source: ASRepository
	var app: ASRepository.App
	
    var body: some View {
		ScrollView {
			if #available(iOS 18, *) {
				_header().flexibleHeaderContent()
			}
			
			VStack(alignment: .leading, spacing: 10) {
				HStack(spacing: 10) {
					if let iconURL = app.iconURL {
						LazyImage(request: .thumbnail(iconURL, size: 111)) { state in
							if let image = state.image {
								image.appIconStyle(size: 111, isCircle: false)
							} else {
								standardIcon
							}
						}
					} else {
						standardIcon
					}

					VStack(alignment: .leading, spacing: 2) {
						Text(app.currentName)
							.font(.title2)
							.fontWeight(.semibold)
							.foregroundColor(.primary)
						Text(app.currentDescription ?? .localized("An awesome application"))
							.font(.subheadline)
							.foregroundColor(.secondary)
						InstalledVersionLabel(app: app)
						
						Spacer()
						
						DownloadButtonView(app: app, showsMenu: true)
					}
					.lineLimit(2)
					.frame(maxWidth: .infinity, alignment: .leading)
				}
				
				Divider()
				_infoPills(app: app)
				Divider()
				
				if _settled {
					_content
				}
			}
			.padding([.horizontal, .bottom])
			.padding(.top, {
				if #available(iOS 18, *) {
					8
				} else {
					0
				}
			}())
		}
		.flexibleHeaderScrollView()
		.shouldSetInset()
		.toolbar {
			NBToolbarButton(
				systemImage: "square.and.arrow.up",
				placement: .topBarTrailing
			) {
				let sharedString = """
				\(app.currentName) - \(app.currentVersion ?? "0")
				\(app.currentDescription ?? .localized("An awesome application"))
				---
				\(source.website?.absoluteString ?? source.name ?? "")
				"""
				UIActivityViewController.show(activityItems: [sharedString])
			}
		}
		.task {
			await _loadStoreInfo()
		}
		.fullScreenCover(isPresented: $_isScreenshotPreviewPresented) {
			if let screenshotURLs = _screenshotURLs {
				ScreenshotPreviewView(
					screenshotURLs: screenshotURLs,
					initialIndex: _selectedScreenshotIndex
				)
			}
		}
    }
	
	/// Waits for the App Store lookup (cached after the first time) for at most
	/// 0.7 s, then shows the page once, with or without it. A lookup that
	/// answers later stays in the cache for the next visit instead of moving
	/// this one.
	private func _loadStoreInfo() async {
		guard !_settled else { return }
		let loader = _itunes
		let bundleId = app.id
		await withTaskGroup(of: Void.self) { group in
			group.addTask { await loader.load(bundleId: bundleId) }
			group.addTask { try? await Task.sleep(nanoseconds: 700_000_000) }
			_ = await group.next()
			var transaction = Transaction()
			transaction.disablesAnimations = true
			withTransaction(transaction) {
				_store = loader.app
				_reviews = loader.reviews
				_settled = true
			}
			// The other child finishes on its own: cancelling the lookup would
			// throw away an answer that the next visit can use.
		}
	}
	
	@ViewBuilder
	private var _content: some View {
		if let screenshotURLs = _screenshotURLs {
			NBSection(.localized("Screenshots")) {
				ScreenshotStrip(urls: screenshotURLs) { index in
					_selectedScreenshotIndex = index
					_isScreenshotPreviewPresented = true
				}
			}

			Divider()
		}

		if
			let currentVer = app.currentVersion,
			let whatsNewDesc = app.currentAppVersion?.localizedDescription
		{
			NBSection(.localized("What's New")) {
				AppVersionInfo(
					version: currentVer,
					date: app.currentDate?.date,
					description: whatsNewDesc
				)
				if let versions = app.versions {
					NavigationLink(
						destination: VersionHistoryView(app: app, versions: versions)
							.navigationTitle(.localized("Version History"))
							.navigationBarTitleDisplayMode(.large)
					) {
						Text(.localized("Version History"))
					}
				}
			}

			Divider()
		}

		if let store = _store {
			ITunesRatingView(app: store)
			ITunesReviewsView(reviews: _reviews)
		}

		if
			let storeNotes = _store?.releaseNotes,
			app.currentAppVersion?.localizedDescription == nil
		{
			NBSection(.localized("What's New")) {
				ExpandableText(text: storeNotes, lineLimit: 4)
					.frame(maxWidth: .infinity, alignment: .leading)
			}
			Divider()
		}

		if let appDesc = app.localizedDescription ?? _store?.description {
			NBSection(.localized("Description")) {
				VStack(alignment: .leading, spacing: 2) {
					ExpandableText(text: appDesc, lineLimit: 3)
				}
				.frame(maxWidth: .infinity, alignment: .leading)
			}

			Divider()
		}

		NBSection(.localized("Information")) {
			VStack(spacing: 12) {
				if let sourceName = source.name {
					_infoRow(title: .localized("Source"), value: sourceName)
				}

				if let developer = app.developer, !developer.isEmpty {
					_infoRow(title: .localized("Developer"), value: developer)
				}

				if let size = app.size {
					_infoRow(title: .localized("Size"), value: size.formattedByteCount)
				}

				if let category = app.category, !category.isEmpty {
					_infoRow(title: .localized("Category"), value: category.capitalized)
				}

				if let version = app.currentVersion, !version.isEmpty {
					_infoRow(title: .localized("Version"), value: version)
				}

				if let date = app.currentDate?.date {
					_infoRow(title: .localized("Updated"), value: DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none))
				}

				if let bundleId = app.id {
					_infoRow(title: .localized("Identifier"), value: bundleId)
				}

				if let store = _store {
					ITunesInfoRows(app: store)
				}
			}
		}

		if let appPermissions = app.appPermissions {
			NBSection(.localized("Permissions")) {
				Group {
					if let entitlements = appPermissions.entitlements {
						NBTitleWithSubtitleView(
							title: .localized("Entitlements"),
							subtitle: entitlements.map(\.name).joined(separator: "\n")
						)
					} else {
						Text(.localized("No Entitlements listed."))
							.font(.subheadline)
							.foregroundStyle(.secondary)
					}
					if let privacyItems = appPermissions.privacy {
						ForEach(privacyItems, id: \.self) { item in
							NBTitleWithSubtitleView(
								title: item.name,
								subtitle: item.usageDescription
							)
						}
					} else {
						Text(.localized("No Privacy Permissions listed."))
							.font(.subheadline)
							.foregroundStyle(.secondary)
					}
				}
				.padding()
				.background(
					RoundedRectangle(cornerRadius: 18, style: .continuous)
						.fill(Color(.quaternarySystemFill))
				)
			}
		}
	}

	/// Screenshots provided by the source, or the App Store ones when the source has none.
	private var _screenshotURLs: [URL]? {
		if !app.currentScreenshotURLs.isEmpty { return app.currentScreenshotURLs }
		guard let store = _store else { return nil }
		let urls = store.screenshotURLs.isEmpty ? store.ipadScreenshotURLs : store.screenshotURLs
		return urls.isEmpty ? nil : urls
	}
	
	var standardIcon: some View {
		Image("App_Unknown").appIconStyle(size: 111, isCircle: false)
	}
	
	var standardHeader: some View {
		Image("App_Unknown")
			.resizable()
			.aspectRatio(contentMode: .fill)
			.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
			.clipped()
	}
}

// MARK: - SourceAppsDetailView (Extension): Builders
extension SourceAppsDetailView {
	@available(iOS 18.0, *)
	@ViewBuilder
	private func _header() -> some View {
		ZStack {
			if let iconURL = source.currentIconURL {
				LazyImage(url: iconURL) { state in
					if let image = state.image {
						image.resizable()
							.aspectRatio(contentMode: .fill)
							.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
							.clipped()
					} else {
						standardHeader
					}
				}
			} else {
				standardHeader
			}
			
			NBVariableBlurView()
				.rotationEffect(.degrees(-180))
				.overlay(
					LinearGradient(
						gradient: Gradient(colors: [
							Color.black.opacity(0.8),
							Color.black.opacity(0)
						]),
						startPoint: .top,
						endPoint: .bottom
					)
				)
		}
	}
	
	@ViewBuilder
	private func _infoPills(app: ASRepository.App) -> some View {
		let pillItems = _buildPills(from: app)
		HStack(spacing: 6) {
			ForEach(pillItems.indices, id: \.hashValue) { index in
				let pill = pillItems[index]
				NBPillView(
					title: pill.title,
					icon: pill.icon,
					color: pill.color,
					index: index,
					count: pillItems.count
				)
			}
		}
	}
	
	private func _buildPills(from app: ASRepository.App) -> [NBPillItem] {
		var pills: [NBPillItem] = []
		
		if let version = app.currentVersion {
			pills.append(NBPillItem(title: version, icon: "tag", color: Color.accentColor))
		}
		
		if let size = app.size {
			pills.append(NBPillItem(title: size.formattedByteCount, icon: "archivebox", color: .secondary))
		}
		
		return pills
	}
	
	@ViewBuilder
	private func _infoRow(title: String, value: String) -> some View {
		LabeledContent(title, value: value)
		Divider()
	}
}
