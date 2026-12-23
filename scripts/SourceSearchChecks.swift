// Checks Ksign/Views/Sources/Apps/SourceAppsIndex.swift, the list and search of
// the App Store tab. Run by scripts/check-source-loading.sh.
import Foundation
import SwiftUI

// As in SourceLoadingChecks: colors are not checked, and the app's own
// conformance needs UIKit.
extension Color: Decodable {
	public init(from decoder: Decoder) throws {
		_ = try decoder.singleValueContainer().decode(String.self)
		self = .clear
	}
}

@main
enum SourceSearchChecks {
	struct Seeded: RandomNumberGenerator {
		var state: UInt64
		mutating func next() -> UInt64 {
			state = state &* 6364136223846793005 &+ 1442695040888963407
			return state ^ (state >> 29)
		}
	}
	
	static var failures = 0
	static func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
		guard !condition else { return }
		failures += 1
		if failures <= 10 { print("FAIL \(message())") }
	}
	
	static func source(_ apps: [[String: String]]) -> ASRepository {
		let json: [String: Any] = ["name": "Test", "apps": apps]
		let data = try! JSONSerialization.data(withJSONObject: json)
		return try! JSONDecoder().decode(ASRepository.self, from: data)
	}
	
	static func app(_ name: String, developer: String = "", description: String = "") -> [String: String] {
		["name": name, "bundleIdentifier": "id." + name.filter(\.isASCII).filter(\.isLetter).lowercased(),
		 "developerName": developer, "localizedDescription": description, "version": "1", "versionDate": "2025-0\(1 + name.count % 9)-11"]
	}
	
	/// What the index must find: Foundation's own folding.
	static func fold(_ string: String) -> String {
		string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
	}
	
	/// Names found, in the order shown. Reading every row also proves that no
	/// row points outside the sources.
	static func names(_ index: SourceAppsIndex, _ search: String, _ order: SourceAppsIndex.Order = .source, ascending: Bool = true) -> [String] {
		index.sections(search: search, order: order, ascending: ascending)
			.flatMap(\.refs).map { index.entry($0).app.name ?? "" }
	}
	
	/// Times a list of 32,000 apps (reported, not checked).
	static func time() {
		var random = Seeded(state: 1)
		let words = ["video", "Player", "music", "Éditeur", "photo", "manager", "with", "ads", "removed", "premium", "unlocked", "and", "the", "for", "camera", "game", "•", "2025"]
		func text(_ count: Int) -> String { (0..<count).map { _ in words.randomElement(using: &random)! }.joined(separator: " ") }
		let sources = (0..<4).map { _ in source((0..<8_000).map { _ in app(text(3), developer: text(2), description: text(40)) }) }
		func milliseconds(_ runs: Int, _ body: () -> Void) -> String {
			let best = (0..<runs).map { _ -> UInt64 in
				let start = DispatchTime.now().uptimeNanoseconds
				body()
				return DispatchTime.now().uptimeNanoseconds - start
			}.min()!
			return String(format: "%.2f ms", Double(best) / 1e6)
		}
		let index = SourceAppsIndex(sources: sources)
		print("32,000 apps: index \(milliseconds(1) { _ = names2(index, "zz") }), sort keys and first name sort \(milliseconds(1) { _ = index.sections(search: "", order: .name, ascending: true) })")
		for search in ["v", "vi", "camera", "premium video", "nothing"] {
			print("  \"\(search)\": \(milliseconds(9) { _ = names2(index, search) })")
		}
		var blob: [UInt8] = []
		for source in sources { for app in source.apps { SourceAppsIndex.appendFolded(app.localizedDescription ?? "", to: &blob) } }
		let needle = Array("nothing".utf8)
		blob.withUnsafeBufferPointer { b in
			var found = 0 // used, or the calls are optimized away
			let ours = milliseconds(9) { found += ks_find(b.baseAddress!, b.count, needle, needle.count) == nil ? 0 : 1 }
			let system = milliseconds(9) { found += memmem(b.baseAddress!, b.count, needle, needle.count) == nil ? 0 : 1 }
			expect(found == 0, "\"nothing\" is in the texts")
			print("  scan of \(b.count / 1_000_000) MB: ks_find \(ours), memmem \(system)")
		}
	}
	static func names2(_ index: SourceAppsIndex, _ search: String) -> Int {
		index.sections(search: search, order: .source, ascending: true)[0].refs.count
	}
	
	static func main() {
		// The crash: a list built from one source, a second one added, then a
		// search that only matches an app of the new source.
		let first = source([app("Alpha"), app("Beta")])
		let second = source([app("Gamma"), app("Delta"), app("Zebra")])
		let index = SourceAppsIndex(sources: [first])
		expect(names(index, "zebra") == [], "zebra found before its source was added")
		index.load([first, second])
		expect(names(index, "zebra") == ["Zebra"], "app of an added source not found")
		expect(names(index, "").count == 5, "added source missing from the full list")
		expect(names(index, "a", .name).count == 5 && names(index, "a", .date).count == 5, "sorted lists after adding a source")
		index.load([first])
		expect(names(index, "zebra") == [] && names(index, "", .name) == ["Alpha", "Beta"], "apps of a removed source still listed")
		// A source refreshed with fewer apps, as at launch when the saved copy
		// is replaced: the list crashed on a row whose app was gone.
		index.load([second])
		expect(names(index, "").count == 3, "saved copy")
		index.load([source([app("Gamma")])])
		for order in [SourceAppsIndex.Order.source, .name, .date] {
			expect(names(index, "", order) == ["Gamma"] && names(index, "zebra", order) == [], "apps gone from a refreshed source, \(order)")
		}
		index.load([])
		expect(names(index, "alpha") == [] && names(index, "") == [], "empty sources")
		
		// Relevance: name starts with it, word of the name, inside the name,
		// developer, description.
		index.load([source([
			app("Tool", description: "takes camera pictures"), app("Studio", developer: "Camera Inc"),
			app("Webcamera"), app("Pro Camera"), app("Caméra Plus"),
		])])
		expect(names(index, "  CAMERA ") == ["Caméra Plus", "Pro Camera", "Webcamera", "Studio", "Tool"], "order of matches: \(names(index, "camera"))")
		let onlyPro = index.sections(search: "camera", order: .source, ascending: true, filter: { $0.name == "Pro Camera" })
		expect(onlyPro.flatMap(\.refs).count == 1, "filter with a search")
		
		// Random sources and searches, against a plain search of every field.
		var random = Seeded(state: 20261222)
		let parts = ["cam", "Cam", "é", "ÉA", "tube", "You", " ", "-", "2", "名前", "ß", "x", "a", "ab", "🙂"]
		func text(_ random: inout Seeded, _ length: Int) -> String {
			(0..<length).map { _ in parts.randomElement(using: &random)! }.joined()
		}
		
		// Folding: same bytes as Foundation, combining accents included.
		let letters = ["a", "Z", "e\u{301}", "É", "\u{301}", "ß", "İ", "ı", "ﬁ", "Å", "Ⅷ", "名", "🇫🇷", "👨‍👩‍👧", " ", "\r\n", "9", "ế", "ا\u{64E}", "Σ", "ς", "Ａ", "@", "[", "`", "{"]
		for _ in 0..<20_000 {
			let string = (0..<Int.random(in: 0...6, using: &random)).map { _ in letters.randomElement(using: &random)! }.joined()
			var bytes: [UInt8] = []
			SourceAppsIndex.appendFolded(string, to: &bytes)
			expect(bytes == Array(fold(string).utf8), "folding \(string.unicodeScalars.map { String($0.value, radix: 16) })")
		}
		
		// Byte search: same answer as looking at every position, on lengths
		// around the 64-byte blocks, with needles that repeat.
		for _ in 0..<20_000 {
			let haystack = (0..<Int.random(in: 1...200, using: &random)).map { _ in UInt8.random(in: 97...99, using: &random) }
			let needle = (0..<Int.random(in: 1...6, using: &random)).map { _ in UInt8.random(in: 97...99, using: &random) }
			let wanted = haystack.count < needle.count ? nil : (0...(haystack.count - needle.count)).first { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
			let found = haystack.withUnsafeBufferPointer { h in ks_find(h.baseAddress!, h.count, needle, needle.count).map { h.baseAddress!.distance(to: $0) } }
			expect(found == wanted, "ks_find \(needle) in \(haystack.count) bytes: \(found as Int?) instead of \(wanted as Int?)")
		}
		
		var searches = 0
		for _ in 0..<150 {
			let sources = (0..<Int.random(in: 0...4, using: &random)).map { _ in
				source((0..<Int.random(in: 1...12, using: &random)).map { _ in
					app(text(&random, Int.random(in: 0...4, using: &random)),
						developer: text(&random, Int.random(in: 0...2, using: &random)),
						description: text(&random, Int.random(in: 0...6, using: &random)))
				})
			}
			// Same object reloaded, as when sources are added and removed.
			index.load(sources)
			if Bool.random(using: &random) { index.prepareSearch() } // races with the search below
			let apps = sources.flatMap(\.apps)
			for _ in 0..<12 {
				let search = text(&random, Int.random(in: 0...3, using: &random))
				let needle = fold(search.trimmingCharacters(in: .whitespacesAndNewlines))
				let wanted = apps.filter { app in
					needle.isEmpty || [app.name, app.developer, app.id, app.localizedDescription].contains {
						Data(fold($0 ?? "").utf8).range(of: Data(needle.utf8)) != nil
					}
				}.map { $0.name ?? "" }.sorted()
				for order in [SourceAppsIndex.Order.source, .name, .date] {
					for ascending in [true, false] {
						let found = names(index, search, order, ascending: ascending)
						expect(found.sorted() == wanted, "search \"\(search)\" \(order): \(found.count) apps instead of \(wanted.count)")
						searches += 1
						if order == .name {
							let keys = found.map { fold($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
							func section(_ key: String) -> Int {
								guard let first = key.utf8.first, (97...122).contains(first) else { return 1000 }
								return ascending ? Int(first) : -Int(first)
							}
							expect(zip(keys, keys.dropFirst()).allSatisfy { section($0) < section($1) || (section($0) == section($1) && (ascending ? $0 <= $1 : $0 >= $1)) }, "names out of order for \"\(search)\"")
						}
					}
				}
			}
		}
		
		if failures > 0 {
			print("\(failures) source search check(s) failed")
			exit(1)
		}
		time()
		print("Source search checks passed (added and removed sources, relevance, \(searches) random lists)")
	}
}
