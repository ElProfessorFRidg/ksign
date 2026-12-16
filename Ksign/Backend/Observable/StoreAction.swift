//
//  StoreAction.swift
//  Ksign
//
//  What the store button does for an app, from what is already on the
//  device. Pure logic (no UIKit, no Core Data) so it is checked in CI.
//

import Foundation

/// What Ksign knows about one bundle identifier.
struct StorePresence: Equatable {
	/// Version installed on the device, nil if not installed (or unknown).
	var installedVersion: String?
	/// Best signed copy in the library that can still be installed.
	var signedVersion: String?
	/// Best downloaded (unsigned) copy in the library.
	var importedVersion: String?

	static let none = StorePresence()
}

enum StoreAction: Equatable {
	/// Installed and up to date.
	case open
	/// A signed copy of this version is ready: install it.
	case install
	/// A downloaded copy of this version is ready: sign it (then install).
	case sign
	/// Nothing usable on the device: download it.
	case get

	/// Decide the main action for a source app.
	///
	/// `isUpdate` is true when an older version is installed, so the button
	/// reads "Update" whatever it does underneath.
	static func resolve(
		sourceVersion: String?,
		presence: StorePresence
	) -> (action: StoreAction, isUpdate: Bool) {
		// Version unknown in the source: any copy counts as the right one.
		func matches(_ version: String?) -> Bool {
			guard let version else { return false }
			guard let sourceVersion else { return true }
			return AppVersion.compare(version, sourceVersion) != .orderedAscending
		}

		if let installed = presence.installedVersion {
			// Installed but its version is unknown: nothing to compare, open it.
			if installed.isEmpty || matches(installed) { return (.open, false) }
			if matches(presence.signedVersion) { return (.install, true) }
			if matches(presence.importedVersion) { return (.sign, true) }
			return (.get, true)
		}
		if matches(presence.signedVersion) { return (.install, false) }
		if matches(presence.importedVersion) { return (.sign, false) }
		return (.get, false)
	}
}

/// Version strings as sources and Info.plist write them:
/// "1.2", "1.2.0", "v1.10", "2.3 (456)", "1.0-beta2".
enum AppVersion {
	static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
		let a = components(lhs)
		let b = components(rhs)
		for index in 0..<max(a.count, b.count) {
			// A missing part is 0; a trailing word marks a pre-release
			// ("1.0-beta" is older than "1.0").
			guard index < a.count else {
				if let j = Int(b[index]) { if j != 0 { return .orderedAscending } else { continue } }
				return .orderedDescending
			}
			guard index < b.count else {
				if let i = Int(a[index]) { if i != 0 { return .orderedDescending } else { continue } }
				return .orderedAscending
			}
			let x = a[index]
			let y = b[index]
			if let i = Int(x), let j = Int(y) {
				if i != j { return i < j ? .orderedAscending : .orderedDescending }
				continue
			}
			let result = x.compare(y, options: [.numeric, .caseInsensitive])
			if result != .orderedSame { return result }
		}
		return .orderedSame
	}

	static func components(_ version: String) -> [Substring] {
		var trimmed = Substring(version.trimmingCharacters(in: .whitespacesAndNewlines))
		if let first = trimmed.first, first == "v" || first == "V" {
			trimmed = trimmed.dropFirst()
		}
		var parts = trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
		// "1.2" and "1.2.0" are the same version.
		while parts.count > 1, let last = parts.last, Int(last) == 0 {
			parts.removeLast()
		}
		return parts
	}
}

/// Installed apps that a source offers in a newer version.
enum UpdateFinder {
	/// The newest offer for each installed bundle ID, kept only when newer than
	/// what is installed. Apps whose installed version is unknown are skipped.
	static func updates<Offer>(
		installed: [String: String],
		offers: [Offer],
		id: (Offer) -> String?,
		version: (Offer) -> String?
	) -> [Offer] {
		var best: [String: (offer: Offer, version: String)] = [:]
		for offer in offers {
			guard
				let bundleID = id(offer),
				let installedVersion = installed[bundleID], !installedVersion.isEmpty,
				let offered = version(offer), !offered.isEmpty,
				AppVersion.compare(offered, installedVersion) == .orderedDescending
			else { continue }
			if let current = best[bundleID], AppVersion.compare(offered, current.version) != .orderedDescending {
				continue
			}
			best[bundleID] = (offer, offered)
		}
		return best.values.map(\.offer)
	}
}
