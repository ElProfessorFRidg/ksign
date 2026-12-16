//
//  PluginIdentifiers.swift
//  Ksign
//
//  Extensions and watch apps must keep the app's identifier as a prefix, or
//  iOS refuses the install. zsign renames them when it signs with a new
//  identifier; this covers what it leaves: "Only Modify" (zsign does not
//  run) and the FileProvider document group.
//

import Foundation

enum PluginIdentifiers {
	/// `value` with `old` replaced by `new`, or nil if nothing changes.
	/// A value that already holds `new` is left alone, so a second pass (or
	/// zsign after this) cannot turn `com.app.a` into `com.app.a.a`.
	static func renamed(_ value: String, old: String, new: String) -> String? {
		guard !old.isEmpty, old != new, value.contains(old) else { return nil }
		if new.contains(old), value.contains(new) { return nil }
		return value.replacingOccurrences(of: old, with: new)
	}

	/// Rewrites one bundle's Info.plist. `zsignRenames`: zsign will rename
	/// the identifiers itself, so only the keys it skips are changed here.
	/// Returns true if something changed.
	@discardableResult
	static func rewrite(_ info: NSMutableDictionary, old: String, new: String, zsignRenames: Bool) -> Bool {
		var changed = false
		if !zsignRenames {
			for key in ["CFBundleIdentifier", "WKCompanionAppBundleIdentifier"] {
				if let value = info[key] as? String, let renamed = renamed(value, old: old, new: new) {
					info[key] = renamed
					changed = true
				}
			}
		}
		// Copied: the dictionary read from a plist is immutable inside.
		guard let ext = (info["NSExtension"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary else {
			return changed
		}
		var extChanged = false
		if !zsignRenames, let attributes = (ext["NSExtensionAttributes"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary,
		   let value = attributes["WKAppBundleIdentifier"] as? String,
		   let renamed = renamed(value, old: old, new: new) {
			attributes["WKAppBundleIdentifier"] = renamed
			ext["NSExtensionAttributes"] = attributes
			extChanged = true
		}
		if let value = ext["NSExtensionFileProviderDocumentGroup"] as? String,
		   let renamed = renamed(value, old: old, new: new) {
			ext["NSExtensionFileProviderDocumentGroup"] = renamed
			extChanged = true
		}
		if extChanged {
			info["NSExtension"] = ext
		}
		return changed || extChanged
	}

	/// Every .app and .appex inside `app` (not `app` itself).
	static func rewriteBundles(in app: URL, old: String, new: String, zsignRenames: Bool) {
		guard let enumerator = FileManager.default.enumerator(
			at: app,
			includingPropertiesForKeys: [.isDirectoryKey],
			options: [.skipsHiddenFiles]
		) else { return }
		for case let url as URL in enumerator {
			let ext = url.pathExtension
			guard ext == "app" || ext == "appex" else { continue }
			let plist = url.appendingPathComponent("Info.plist")
			guard let info = readPlist(plist) else { continue }
			if rewrite(info, old: old, new: new, zsignRenames: zsignRenames) {
				writePlist(info, to: plist)
			}
		}
	}

	static func readPlist(_ url: URL) -> NSMutableDictionary? {
		guard let data = try? Data(contentsOf: url) else { return nil }
		return (try? PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary)?
			.mutableCopy() as? NSMutableDictionary
	}

	static func writePlist(_ dictionary: NSDictionary, to url: URL) {
		guard let data = try? PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0) else { return }
		try? data.write(to: url, options: .atomic)
	}
}
