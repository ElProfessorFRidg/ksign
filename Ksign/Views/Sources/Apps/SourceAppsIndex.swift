//
//  SourceAppsIndex.swift
//  Ksign
//

import Foundation
#if canImport(AltSourceKit)
import AltSourceKit
#endif

/// The apps of some sources, searchable and sortable: what the app list shows.
///
/// Owns the sources it was built from. They change only through `load`, which
/// drops everything derived from the previous ones. The list used to receive
/// new sources without rebuilding its entries: the search index then covered
/// apps the entries did not have, and searching crashed (index out of range).
/// No UIKit, checked by scripts/SourceSearchChecks.swift.
final class SourceAppsIndex {
	typealias Entry = (source: ASRepository, app: ASRepository.App)

	/// 8 bytes per app instead of a 520-byte copy of the source and the app:
	/// on a 10,885-app source each list (all, sorted, sections) was ~5.7 MB.
	struct Ref: Equatable {
		let source: Int32
		let app: Int32
	}

	enum Order {
		/// As listed by the source; best matches first while searching.
		case source
		case name
		case date
	}

	struct Section {
		/// Letter or day; nil for `Order.source`, which has a single section.
		let title: String?
		var refs: [Ref]
	}

	private(set) var sources: [ASRepository] = []

	// Built once per `load`, not on every keystroke or sort change.
	private var _entries: [Ref] = []
	private var _nameKeys: [String]?
	private var _dates: [Date]?
	private var _search: SearchIndex?

	private struct SearchIndex {
		var blob: [UInt8] = []
		/// Start of each app in the blob, end of its name, end of its developer and ID.
		var starts: [Int] = []
		var nameEnds: [Int] = []
		var idEnds: [Int] = []
	}

	init(sources: [ASRepository]) {
		load(sources)
	}

	func load(_ sources: [ASRepository]) {
		self.sources = sources
		var refs: [Ref] = []
		refs.reserveCapacity(sources.reduce(0) { $0 + $1.apps.count })
		for (sourceIndex, source) in sources.enumerated() {
			for appIndex in source.apps.indices {
				refs.append(Ref(source: Int32(sourceIndex), app: Int32(appIndex)))
			}
		}
		_entries = refs
		_nameKeys = nil
		_dates = nil
		_search = nil
	}

	/// `ref` must come from `sections` called since the last `load`.
	func entry(_ ref: Ref) -> Entry {
		let source = sources[Int(ref.source)]
		return (source, source.apps[Int(ref.app)])
	}

	/// The apps matching `search` and `filter`, sorted and grouped.
	func sections(
		search: String,
		order: Order,
		ascending: Bool,
		filter: ((ASRepository.App) -> Bool)? = nil
	) -> [Section] {
		var (matched, ranks) = _matches(search)
		if let filter {
			var keptRanks: [UInt8] = []
			var kept: [Int] = []
			for (position, index) in matched.enumerated() where filter(entry(_entries[index]).app) {
				kept.append(index)
				if !ranks.isEmpty { keptRanks.append(ranks[position]) }
			}
			matched = kept
			ranks = keptRanks
		}

		switch order {
		case .source: return [Section(title: nil, refs: _inSourceOrder(matched, ranks: ranks, ascending: ascending))]
		case .name: return _byLetter(matched, ascending: ascending)
		case .date: return _byDay(matched, ascending: ascending)
		}
	}

	// MARK: Order

	private func _inSourceOrder(_ matched: [Int], ranks: [UInt8], ascending: Bool) -> [Ref] {
		let ordered = ascending ? matched : matched.reversed()
		guard !ranks.isEmpty else { return ordered.map { _entries[$0] } }
		// Best matches first (name before description), source order kept
		// inside each group: a stable counting sort, linear in the hits.
		let orderedRanks = ascending ? ranks : ranks.reversed()
		var buckets = [[Ref]](repeating: [], count: 5)
		for (index, rank) in zip(ordered, orderedRanks) {
			buckets[Int(rank)].append(_entries[index])
		}
		return Array(buckets.joined())
	}

	private func _byLetter(_ matched: [Int], ascending: Bool) -> [Section] {
		let keys = _sortKeys
		let order = matched.sorted { ascending ? keys[$0] < keys[$1] : keys[$0] > keys[$1] }
		var grouped: [String: [Ref]] = [:]
		for index in order {
			// Folded keys are lowercase: a-z become sections A-Z, the rest "#".
			let first = keys[index].utf8.first ?? 0
			let title = (97...122).contains(first) ? String(UnicodeScalar(first - 32)) : "#"
			grouped[title, default: []].append(_entries[index])
		}
		let titles = grouped.keys.sorted {
			if $0 == "#" { return false }
			if $1 == "#" { return true }
			return ascending ? $0 < $1 : $0 > $1
		}
		return titles.map { Section(title: $0, refs: grouped[$0] ?? []) }
	}

	private func _byDay(_ matched: [Int], ascending: Bool) -> [Section] {
		let dates = _appDates
		let order = matched.sorted { ascending ? dates[$0] < dates[$1] : dates[$0] > dates[$1] }

		let formatter = DateFormatter()
		formatter.dateFormat = "MMMM d, yyyy"

		// Sorted by date, so each day is one run: compute its start and title
		// once per day instead of once per app.
		var sections: [Section] = []
		var dayStart = Date.distantFuture
		var dayEnd = Date.distantPast
		for index in order {
			let date = dates[index]
			if !(date >= dayStart && date < dayEnd) {
				dayStart = Calendar.current.startOfDay(for: date)
				dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
				let title = formatter.string(from: dayStart)
				if sections.last?.title != title { sections.append(Section(title: title, refs: [])) }
			}
			sections[sections.count - 1].refs.append(_entries[index])
		}
		// Sections run opposite to the apps inside them, as before.
		return sections.reversed()
	}

	// MARK: Derived data

	static func fold(_ string: String) -> String {
		string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
	}

	/// Case- and accent-insensitive keys, compared bytewise: same order as the
	/// localized comparison for app names, about 15x faster on 10,000 apps.
	private var _sortKeys: [String] {
		if let keys = _nameKeys { return keys }
		var keys: [String] = []
		keys.reserveCapacity(_entries.count)
		_forEachApp { keys.append(Self.fold(($0.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines))) }
		_nameKeys = keys
		return keys
	}

	private var _appDates: [Date] {
		if let dates = _dates { return dates }
		var dates: [Date] = []
		dates.reserveCapacity(_entries.count)
		_forEachApp { dates.append($0.currentDate?.date ?? .distantPast) }
		_dates = dates
		return dates
	}

	/// Visits every app in `_entries` order without copying the arrays.
	@inline(__always)
	private func _forEachApp(_ body: (ASRepository.App) -> Void) {
		for source in sources {
			for app in source.apps { body(app) }
		}
	}

	// MARK: Search

	/// Every searchable field of every app, folded once into one byte buffer.
	/// A keystroke is then a `memmem` scan (about 300x faster than calling
	/// `localizedCaseInsensitiveContains` on four fields of every app).
	private func _searchIndex() -> SearchIndex {
		if let index = _search { return index }
		var index = SearchIndex()
		index.starts.reserveCapacity(_entries.count)
		index.nameEnds.reserveCapacity(_entries.count)
		index.idEnds.reserveCapacity(_entries.count)
		func append(_ field: String?) {
			guard let field, !field.isEmpty else { return }
			index.blob.append(contentsOf: Self.fold(field).utf8)
			index.blob.append(0)
		}
		// Name first, then developer and bundle ID, then the texts: the first
		// match of an app tells how relevant it is.
		_forEachApp { app in
			index.starts.append(index.blob.count)
			append(app.name)
			index.nameEnds.append(index.blob.count)
			append(app.developer)
			append(app.id)
			index.idEnds.append(index.blob.count)
			append(app.subtitle)
			append(app.description)
			append(app.localizedDescription)
			index.blob.append(0)
		}
		_search = index
		return index
	}

	/// Positions in `_entries` of the matching apps, in order, with how well
	/// each matched: 0 name starts with the text, 1 a word of the name does,
	/// 2 the name contains it, 3 developer or bundle ID, 4 subtitle or
	/// description. No ranks when there is nothing to search for.
	private func _matches(_ search: String) -> (indices: [Int], ranks: [UInt8]) {
		let needle = Array(Self.fold(search.trimmingCharacters(in: .whitespacesAndNewlines)).utf8)
		guard !needle.isEmpty else { return (Array(_entries.indices), []) }

		let index = _searchIndex()
		let starts = index.starts
		let nameEnds = index.nameEnds
		let idEnds = index.idEnds
		var hits: [Int] = []
		var ranks: [UInt8] = []
		index.blob.withUnsafeBufferPointer { haystack in
			needle.withUnsafeBufferPointer { pattern in
				guard let base = haystack.baseAddress, let patternBase = pattern.baseAddress else { return }
				@inline(__always) func isWordByte(_ byte: UInt8) -> Bool {
					// Letters, digits and any non-ASCII byte (part of a letter).
					byte >= 0x80 || (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A)
				}
				var position = 0
				var entry = 0
				while position < haystack.count,
					  let found = memmem(base + position, haystack.count - position, patternBase, pattern.count) {
					var offset = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
					while entry + 1 < starts.count, starts[entry + 1] <= offset { entry += 1 }
					let rank: UInt8
					if offset >= idEnds[entry] {
						rank = 4
					} else if offset >= nameEnds[entry] {
						rank = 3
					} else if offset == starts[entry] {
						rank = 0
					} else {
						// Look for a later match at the start of a word of the name.
						let nameEnd = nameEnds[entry]
						var wordStart = !isWordByte(base[offset - 1])
						while !wordStart, offset + 1 + pattern.count <= nameEnd,
							  let next = memmem(base + offset + 1, nameEnd - offset - 1, patternBase, pattern.count) {
							offset = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(next))
							wordStart = !isWordByte(base[offset - 1])
						}
						rank = wordStart ? 1 : 2
					}
					hits.append(entry)
					ranks.append(rank)
					// Skip to the next app: one hit per app is enough.
					position = entry + 1 < starts.count ? starts[entry + 1] : haystack.count
				}
			}
		}
		return (hits, ranks)
	}
}
