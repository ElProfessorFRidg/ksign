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
	
	/// Names found, in the order shown. Reading every row also proves that no
	/// row points outside the sources.
	static func names(_ index: SourceAppsIndex, _ search: String, _ order: SourceAppsIndex.Order = .source, ascending: Bool = true) -> [String] {
		index.sections(search: search, order: order, ascending: ascending)
			.flatMap(\.refs).map { index.entry($0).app.name ?? "" }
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
			let apps = sources.flatMap(\.apps)
			for _ in 0..<12 {
				let search = text(&random, Int.random(in: 0...3, using: &random))
				let needle = SourceAppsIndex.fold(search.trimmingCharacters(in: .whitespacesAndNewlines))
				let wanted = apps.filter { app in
					needle.isEmpty || [app.name, app.developer, app.id, app.localizedDescription].contains {
						Data(SourceAppsIndex.fold($0 ?? "").utf8).range(of: Data(needle.utf8)) != nil
					}
				}.map { $0.name ?? "" }.sorted()
				for order in [SourceAppsIndex.Order.source, .name, .date] {
					for ascending in [true, false] {
						let found = names(index, search, order, ascending: ascending)
						expect(found.sorted() == wanted, "search \"\(search)\" \(order): \(found.count) apps instead of \(wanted.count)")
						searches += 1
					}
				}
			}
		}
		
		if failures > 0 {
			print("\(failures) source search check(s) failed")
			exit(1)
		}
		print("Source search checks passed (added and removed sources, relevance, \(searches) random lists)")
	}
}
