//
//  SigningChecks.swift
//  Checks for PluginIdentifiers (run in CI with the app's source file).
//

import Foundation

@main
enum SigningChecks {
	static func expect(_ condition: Bool, _ message: String) {
		if !condition {
			FileHandle.standardError.write("FAILED: \(message)\n".data(using: .utf8)!)
			exit(1)
		}
	}

	static func main() {
		let r = PluginIdentifiers.renamed
		expect(r("app.ish.iSH.FileProvider", "app.ish.iSH", "app.ish.iSH.a") == "app.ish.iSH.a.FileProvider", "extension gets the new prefix")
		expect(r("app.ish.iSH.a.FileProvider", "app.ish.iSH", "app.ish.iSH.a") == nil, "already renamed: not renamed twice")
		expect(r("com.app.long.ext", "com.app.long", "com.app") == "com.app.ext", "shorter new identifier")
		expect(r("group.com.old", "com.old", "com.new") == "group.com.new", "document group")
		expect(r("com.other", "com.old", "com.new") == nil, "unrelated identifier kept")
		expect(r("com.old", "com.old", "com.old") == nil, "same identifier: nothing to do")
		expect(r("com.old", "", "com.new") == nil, "empty old identifier ignored")

		// Plist rewrite, with nested immutable dictionaries as read from disk.
		func plist() -> NSMutableDictionary {
			let ext = NSDictionary(dictionary: [
				"NSExtensionAttributes": NSDictionary(dictionary: ["WKAppBundleIdentifier": "com.old.watchkitapp"]),
				"NSExtensionFileProviderDocumentGroup": "group.com.old",
			])
			return NSMutableDictionary(dictionary: [
				"CFBundleIdentifier": "com.old.ext",
				"WKCompanionAppBundleIdentifier": "com.old",
				"NSExtension": ext,
			])
		}

		let modifyOnly = plist()
		expect(PluginIdentifiers.rewrite(modifyOnly, old: "com.old", new: "com.new", zsignRenames: false), "only modify: changed")
		expect(modifyOnly["CFBundleIdentifier"] as? String == "com.new.ext", "only modify: bundle ID")
		expect(modifyOnly["WKCompanionAppBundleIdentifier"] as? String == "com.new", "only modify: companion")
		let ext = modifyOnly["NSExtension"] as? NSDictionary
		expect((ext?["NSExtensionAttributes"] as? NSDictionary)?["WKAppBundleIdentifier"] as? String == "com.new.watchkitapp", "only modify: watch app")
		expect(ext?["NSExtensionFileProviderDocumentGroup"] as? String == "group.com.new", "only modify: document group")

		let withZsign = plist()
		expect(PluginIdentifiers.rewrite(withZsign, old: "com.old", new: "com.new", zsignRenames: true), "zsign: changed")
		expect(withZsign["CFBundleIdentifier"] as? String == "com.old.ext", "zsign: bundle ID left to zsign")
		let zext = withZsign["NSExtension"] as? NSDictionary
		expect((zext?["NSExtensionAttributes"] as? NSDictionary)?["WKAppBundleIdentifier"] as? String == "com.old.watchkitapp", "zsign: watch app left to zsign")
		expect(zext?["NSExtensionFileProviderDocumentGroup"] as? String == "group.com.new", "zsign: document group renamed here")

		let plain = NSMutableDictionary(dictionary: ["CFBundleIdentifier": "com.other"])
		expect(!PluginIdentifiers.rewrite(plain, old: "com.old", new: "com.new", zsignRenames: false), "nothing to change: file not rewritten")

		// On disk: a nested .appex is found and rewritten, the root is not.
		let root = FileManager.default.temporaryDirectory.appendingPathComponent("signing-checks-\(UUID().uuidString)/Test.app")
		let appex = root.appendingPathComponent("PlugIns/Share.appex")
		try! FileManager.default.createDirectory(at: appex, withIntermediateDirectories: true)
		PluginIdentifiers.writePlist(NSDictionary(dictionary: ["CFBundleIdentifier": "com.old"]), to: root.appendingPathComponent("Info.plist"))
		PluginIdentifiers.writePlist(NSDictionary(dictionary: ["CFBundleIdentifier": "com.old.share"]), to: appex.appendingPathComponent("Info.plist"))
		PluginIdentifiers.rewriteBundles(in: root, old: "com.old", new: "com.new", zsignRenames: false)
		expect(PluginIdentifiers.readPlist(appex.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String == "com.new.share", "nested extension renamed on disk")
		expect(PluginIdentifiers.readPlist(root.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String == "com.old", "root left to the signing options")
		try? FileManager.default.removeItem(at: root.deletingLastPathComponent())

		print("Signing checks passed (identifiers, plist keys, nested bundles)")
	}
}
