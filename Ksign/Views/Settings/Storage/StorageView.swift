//
//  StorageView.swift
//  Ksign
//
//  What Ksign stores, app by app, and what can be removed safely.
//

import SwiftUI
import CoreData
import NimbleViews

struct StorageView: View {
	struct AppUsage: Identifiable, Sendable {
		let id: String
		let name: String
		let version: String
		let isSigned: Bool
		/// The app itself, without its kept package.
		let appBytes: Int64
		let packageBytes: Int64
		var total: Int64 { appBytes + packageBytes }
	}

	struct Usage: Sendable {
		var apps: [AppUsage] = []
		var archives: Int64 = 0
		var temporary: Int64 = 0
		/// Downloaded copies that also exist signed, same version.
		var redundant: [String] = []
		/// App folders no longer in the library (left by a reset library or an
		/// interrupted import).
		var orphans: [URL] = []
		var orphanBytes: Int64 = 0

		var signed: Int64 { apps.filter(\.isSigned).reduce(0) { $0 + $1.appBytes } }
		var downloaded: Int64 { apps.filter { !$0.isSigned }.reduce(0) { $0 + $1.appBytes } }
		var packages: Int64 { apps.reduce(0) { $0 + $1.packageBytes } }
		var redundantBytes: Int64 {
			let ids = Set(redundant)
			return apps.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.total }
		}
	}

	@State private var _usage: Usage?
	@State private var _isConfirmingRemoval = false
	@State private var _isConfirmingOrphans = false

	var body: some View {
		NBList(.localized("Storage")) {
			if let usage = _usage {
				Section {
					_row(.localized("Signed Apps"), usage.signed, systemImage: "signature")
					_row(.localized("Downloaded Apps"), usage.downloaded, systemImage: "arrow.down.circle")
					_row(.localized("Kept Packages"), usage.packages, systemImage: "shippingbox")
					_row(.localized("Archives"), usage.archives, systemImage: "archivebox")
					_row(.localized("Temporary Files"), usage.temporary, systemImage: "clock")
				}

				Section {
					// Packages are rebuilt on the next install: no confirmation.
					Button {
						PackageCache.removeAll()
						Task { await _load() }
					} label: {
						Label(
							String.localized("Remove Kept Packages") + " (\(Self.format(usage.packages)))",
							systemImage: "shippingbox"
						)
					}
					.disabled(usage.packages == 0)

					Button(role: .destructive) {
						_isConfirmingRemoval = true
					} label: {
						Label(
							String.localized("Remove Downloads Already Signed") + " (\(Self.format(usage.redundantBytes)))",
							systemImage: "trash"
						)
					}
					.disabled(usage.redundant.isEmpty)

					if !usage.orphans.isEmpty {
						Button(role: .destructive) {
							_isConfirmingOrphans = true
						} label: {
							Label(
								String.localized("Remove Files Outside the Library") + " (\(Self.format(usage.orphanBytes)))",
								systemImage: "questionmark.folder"
							)
						}
					}
				}

				Section(.localized("Apps")) {
					ForEach(usage.apps.sorted { $0.total > $1.total }) { app in
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(app.name)
									.lineLimit(1)
								Text(verbatim: "\(app.version) · \(app.isSigned ? String.localized("Signed") : String.localized("Downloaded"))")
									.font(.caption)
									.foregroundStyle(.secondary)
							}
							Spacer()
							Text(Self.format(app.total))
								.font(.subheadline.monospacedDigit())
								.foregroundStyle(.secondary)
						}
					}
				}
			} else {
				ProgressView()
					.frame(maxWidth: .infinity)
			}
		}
		.confirmationDialog(
			.localized("Remove Downloads Already Signed"),
			isPresented: $_isConfirmingRemoval,
			titleVisibility: .visible
		) {
			Button(.localized("Delete"), role: .destructive) {
				_removeRedundant()
			}
		}
		.confirmationDialog(
			.localized("Remove Files Outside the Library"),
			isPresented: $_isConfirmingOrphans,
			titleVisibility: .visible
		) {
			Button(.localized("Delete"), role: .destructive) {
				_removeOrphans()
			}
		}
		.task { await _load() }
	}

	private func _row(_ title: String, _ bytes: Int64, systemImage: String) -> some View {
		LabeledContent {
			Text(Self.format(bytes))
				.monospacedDigit()
		} label: {
			Label(title, systemImage: systemImage)
		}
	}

	static func format(_ bytes: Int64) -> String {
		ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
	}

	// MARK: Loading

	private struct AppRef: Sendable {
		let uuid: String
		let name: String
		let version: String
		let identifier: String
		let isSigned: Bool
		let folder: URL
	}

	private func _load() async {
		// Core Data on its own (main) context, sizes off the main thread.
		var refs: [AppRef] = []
		let context = Storage.shared.context
		let fileManager = FileManager.default
		for app in (try? context.fetch(NSFetchRequest<Signed>(entityName: "Signed"))) ?? [] {
			guard let uuid = app.uuid else { continue }
			refs.append(AppRef(uuid: uuid, name: app.name ?? "", version: app.version ?? "", identifier: app.identifier ?? "", isSigned: true, folder: fileManager.signed(uuid)))
		}
		for app in (try? context.fetch(NSFetchRequest<Imported>(entityName: "Imported"))) ?? [] {
			guard let uuid = app.uuid else { continue }
			refs.append(AppRef(uuid: uuid, name: app.name ?? "", version: app.version ?? "", identifier: app.identifier ?? "", isSigned: false, folder: fileManager.unsigned(uuid)))
		}
		let archives = fileManager.archives
		let temporary = fileManager.temporaryDirectory
		let roots = [fileManager.signed, fileManager.unsigned]

		// Apps just deleted are still being removed from the temporary folder.
		await FileManager.waitForRemovals()

		let usage = await Task.detached(priority: .userInitiated) { () -> Usage in
			let fileManager = FileManager.default
			var usage = Usage()
			// Thousands of files per app: several apps at a time.
			var sizes = [(packages: Int64, folder: Int64)](repeating: (0, 0), count: refs.count)
			sizes.withUnsafeMutableBufferPointer { pointer -> Void in
				let buffer = pointer // each app has its own slot
				DispatchQueue.concurrentPerform(iterations: refs.count) { index in
					let folder = refs[index].folder
					buffer[index] = (PackageCache.size(in: folder), FileManager.default.allocatedSize(of: folder))
				}
			}
			for (ref, (packages, folder)) in zip(refs, sizes) {
				usage.apps.append(AppUsage(
					id: ref.uuid,
					name: ref.name,
					version: ref.version,
					isSigned: ref.isSigned,
					appBytes: max(0, folder - packages),
					packageBytes: packages
				))
			}
			usage.archives = fileManager.allocatedSize(of: archives)
			usage.temporary = fileManager.allocatedSize(of: temporary)
			let signedVersions = Set(refs.filter(\.isSigned).map { "\($0.identifier)@\($0.version)" })
			usage.redundant = refs
				.filter { !$0.isSigned && !$0.identifier.isEmpty && signedVersions.contains("\($0.identifier)@\($0.version)") }
				.map(\.uuid)
			
			// Folders with no library entry. Recent ones are skipped: an import
			// or signing in progress creates its folder before its entry.
			// By folder name (the app's uuid), per root: no path spelling issues.
			let known = [Set(refs.filter(\.isSigned).map(\.uuid)), Set(refs.filter { !$0.isSigned }.map(\.uuid))]
			let settled = Date().addingTimeInterval(-15 * 60)
			for (root, known) in zip(roots, known) {
				let folders = (try? fileManager.contentsOfDirectory(
					at: root,
					includingPropertiesForKeys: [.contentModificationDateKey],
					options: [.skipsHiddenFiles]
				)) ?? []
				for folder in folders where !known.contains(folder.lastPathComponent) {
					let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
					guard modified < settled else { continue }
					usage.orphans.append(folder)
					usage.orphanBytes += fileManager.allocatedSize(of: folder)
				}
			}
			return usage
		}.value
		_usage = usage
	}

	private func _removeOrphans() {
		guard let orphans = _usage?.orphans, !orphans.isEmpty else { return }
		Task {
			await Task.detached(priority: .userInitiated) {
				for folder in orphans {
					try? FileManager.default.removeItem(at: folder)
				}
			}.value
			await _load()
		}
	}
	
	private func _removeRedundant() {
		guard let ids = _usage?.redundant, !ids.isEmpty else { return }
		let request = NSFetchRequest<Imported>(entityName: "Imported")
		request.predicate = NSPredicate(format: "uuid IN %@", ids)
		for app in (try? Storage.shared.context.fetch(request)) ?? [] {
			Storage.shared.deleteApp(for: app)
		}
		Task { await _load() }
	}
}
