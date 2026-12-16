//
//  StoreActionChecks.swift
//  Checks the store button choice (Open / Install / Sign / Get) and version
//  comparison. Run by CI: swiftc StoreAction.swift StoreActionChecks.swift
//

import Foundation

@main
enum StoreActionChecks {
	static func main() {
		func check(_ a: String, _ b: String, _ want: ComparisonResult, line: Int = #line) {
		    let got = AppVersion.compare(a, b)
		    let rev = AppVersion.compare(b, a)
		    let wantRev: ComparisonResult = want == .orderedSame ? .orderedSame : (want == .orderedAscending ? .orderedDescending : .orderedAscending)
		    if got != want || rev != wantRev { print("FAIL line \(line): \(a) vs \(b) got \(got.rawValue)/\(rev.rawValue)"); exit(1) }
		}
		check("1.2", "1.2.0", .orderedSame)
		check("1.2", "1.10", .orderedAscending)
		check("v1.10", "1.9", .orderedDescending)
		check("1.0", "1.0-beta", .orderedDescending)
		check("1.0-beta", "1.0-beta2", .orderedAscending)
		check("1.0-beta2", "1.0-beta10", .orderedAscending)
		check("2.3 (456)", "2.3", .orderedDescending)
		check("1.2", "1.2.1", .orderedAscending)
		check(" 3.0 ", "3", .orderedSame)
		check("10.0.0", "9.99", .orderedDescending)
		check("1.0.0", "1", .orderedSame)
		check("0", "0.0.0", .orderedSame)
		check("1.0a", "1.0b", .orderedAscending)
		func act(_ src: String?, _ p: StorePresence) -> String { let r = StoreAction.resolve(sourceVersion: src, presence: p); return "\(r.action)\(r.isUpdate ? "+upd" : "")" }
		let cases: [(String?, StorePresence, String)] = [
		  ("1.2", .none, "get"),
		  ("1.2", StorePresence(installedVersion: "1.2"), "open"),
		  ("1.2", StorePresence(installedVersion: "1.3"), "open"),
		  ("1.2", StorePresence(installedVersion: "1.1"), "get+upd"),
		  ("1.2", StorePresence(installedVersion: "1.1", signedVersion: "1.2"), "install+upd"),
		  ("1.2", StorePresence(installedVersion: "1.1", importedVersion: "1.2"), "sign+upd"),
		  ("1.2", StorePresence(installedVersion: "1.1", signedVersion: "1.1", importedVersion: "1.2"), "sign+upd"),
		  ("1.2", StorePresence(signedVersion: "1.2"), "install"),
		  ("1.2", StorePresence(signedVersion: "1.1"), "get"),
		  ("1.2", StorePresence(importedVersion: "1.2.0"), "sign"),
		  ("1.2", StorePresence(signedVersion: "1.2", importedVersion: "1.2"), "install"),
		  (nil, StorePresence(importedVersion: "1.0"), "sign"),
		  (nil, StorePresence(installedVersion: "1.0"), "open"),
		  ("1.2", StorePresence(installedVersion: ""), "open"),
		  ("1.2", StorePresence(importedVersion: ""), "get"),
		]
		for (src, p, want) in cases { let got = act(src, p); if got != want { print("FAIL \(String(describing: src)) \(p) got \(got) want \(want)"); exit(1) } }
		// Updates: newest offer per installed app, only when newer.
		typealias Offer = (id: String?, version: String?, source: String)
		let offers: [Offer] = [
			("com.a", "1.2", "s1"), ("com.a", "1.3", "s2"), ("com.a", "1.10", "s3"),
			("com.b", "2.0", "s1"),
			("com.c", "3.0", "s1"),
			("com.d", "1.0", "s1"),
			(nil, "9", "s1"), ("com.e", nil, "s1"),
		]
		let installed = ["com.a": "1.2", "com.b": "2.0.0", "com.c": "", "com.e": "1.0", "com.f": "1.0"]
		let found = UpdateFinder.updates(installed: installed, offers: offers, id: { $0.id }, version: { $0.version })
		let summary = found.map { "\($0.id!)@\($0.version!)/\($0.source)" }.sorted()
		if summary != ["com.a@1.10/s3"] { print("FAIL updates: \(summary)"); exit(1) }

		// Screenshot cells: size known before the image loads.
		func near(_ a: CGFloat?, _ b: CGFloat) -> Bool { a.map { abs($0 - b) < 0.0001 } ?? false }
		let store = URL(string: "https://is1-ssl.mzstatic.com/image/thumb/Purple/v4/ab/cd/Screen.png/392x696bb.jpg")!
		let storeLandscape = URL(string: "https://is2-ssl.mzstatic.com/image/thumb/x/2048x1536bb.png")!
		if !near(ScreenshotGeometry.ratio(fromStoreURL: store), 392.0 / 696.0)
			|| !near(ScreenshotGeometry.ratio(fromStoreURL: storeLandscape), 2048.0 / 1536.0)
			|| ScreenshotGeometry.ratio(fromStoreURL: URL(string: "https://example.com/392x696bb.jpg")!) != nil
			|| ScreenshotGeometry.ratio(fromStoreURL: URL(string: "https://is1-ssl.mzstatic.com/a/b/0x696bb.jpg")!) != nil
			|| ScreenshotGeometry.ratio(fromStoreURL: URL(string: "https://is1-ssl.mzstatic.com/a/b/screen.jpg")!) != nil
		{ print("FAIL screenshot ratio from URL"); exit(1) }
		let phone = ScreenshotGeometry.cellSize(ratio: ScreenshotGeometry.phoneRatio, maxWidth: 361)
		let wide = ScreenshotGeometry.cellSize(ratio: 2048.0 / 1536.0, maxWidth: 361)
		let broken = ScreenshotGeometry.cellSize(ratio: .nan, maxWidth: 361)
		// Compared field by field: CGSize is Equatable only with CoreGraphics imported on macOS.
		func same(_ a: CGSize, _ w: CGFloat, _ h: CGFloat) -> Bool { a.width == w && a.height == h }
		if !same(phone, 185, 400) || !same(wide, 361, 400) || !same(broken, 185, 400) {
			print("FAIL screenshot cells: \(phone) \(wide) \(broken)"); exit(1)
		}
		print("StoreAction checks passed (\(cases.count) actions, 13 version pairs, updates, screenshot cells)")
	}
}
