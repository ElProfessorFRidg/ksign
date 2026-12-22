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
	private var _entries: [Ref] = []
	/// Built once per `load`, not on every keystroke or sort change.
	private var _derived = Derived(sources: [])
	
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
		_derived = Derived(sources: sources)
	}
	
	/// Builds the search index in the background, so the first letter typed
	/// does not wait for it. A search started meanwhile waits for this work
	/// instead of doing it again.
	func prepareSearch() {
		let derived = _derived
		DispatchQueue.global(qos: .userInitiated).async { _ = derived.search }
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
		let keys = _derived.nameKeys
		// Folded keys are lowercase: a-z become sections A-Z, the rest "#".
		var letters = [[Ref]](repeating: [], count: 26)
		var others: [Ref] = []
		for index in _sorted(matched, by: ascending ? \.namesAscending : \.namesDescending) {
			let letter = Int(keys[index].utf8.first ?? 0) - 97
			if letters.indices.contains(letter) {
				letters[letter].append(_entries[index])
			} else {
				others.append(_entries[index])
			}
		}
		var sections = letters.enumerated().map { letter, refs in
			Section(title: String(UnicodeScalar(UInt8(65 + letter))), refs: refs)
		}
		if !ascending { sections.reverse() }
		sections.append(Section(title: "#", refs: others))
		return sections.filter { !$0.refs.isEmpty }
	}
	
	/// `matched` (positions in `_entries`, increasing) in the order of the whole
	/// list, which is sorted once instead of for every search.
	private func _sorted(_ matched: [Int], by order: KeyPath<Derived, [Int]>) -> [Int] {
		let all = _derived[keyPath: order]
		guard matched.count < all.count else { return all }
		var isMatched = [Bool](repeating: false, count: all.count)
		for index in matched { isMatched[index] = true }
		return all.filter { isMatched[$0] }
	}
	
	private func _byDay(_ matched: [Int], ascending: Bool) -> [Section] {
		let dates = _derived.dates
		let order = _sorted(matched, by: ascending ? \.datesAscending : \.datesDescending)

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

	// MARK: Search
	
	/// Positions in `_entries` of the matching apps, in order, with how well
	/// each matched: 0 name starts with the text, 1 a word of the name does,
	/// 2 the name contains it, 3 developer or bundle ID, 4 subtitle or
	/// description. No ranks when there is nothing to search for.
	private func _matches(_ search: String) -> (indices: [Int], ranks: [UInt8]) {
		var needle: [UInt8] = []
		Self.appendFolded(search.trimmingCharacters(in: .whitespacesAndNewlines), to: &needle)
		guard !needle.isEmpty else { return (Array(_entries.indices), []) }

		let index = _derived.search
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
					  let found = ks_find(base + position, haystack.count - position, patternBase, pattern.count) {
					var offset = base.distance(to: found)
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
							  let next = ks_find(base + offset + 1, nameEnd - offset - 1, patternBase, pattern.count) {
							offset = base.distance(to: next)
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
	
	// MARK: Folding
	
	/// Appends `string` without case or accents, as UTF-8. Same result as
	/// `folding(options:)`, which is only called for the few characters that
	/// are not ASCII: it was most of the time spent building the index.
	static func appendFolded(_ string: String, to bytes: inout [UInt8]) {
		var string = string
		string.withUTF8 { utf8 in
			var position = 0
			while position < utf8.count {
				var end = position
				while end < utf8.count, utf8[end] < 0x80 { end += 1 }
				// The letter before a non-ASCII run goes with it: the run can
				// start with an accent that combines with that letter.
				let plainEnd = end < utf8.count && end > position ? end - 1 : end
				if plainEnd > position {
					let start = bytes.count
					bytes.append(contentsOf: UnsafeBufferPointer(rebasing: utf8[position..<plainEnd]))
					bytes.withUnsafeMutableBufferPointer { buffer in
						for i in start..<buffer.count where buffer[i] &- 0x41 < 26 { buffer[i] |= 0x20 }
					}
				}
				guard end < utf8.count else { return }
				var runEnd = end
				while runEnd < utf8.count, utf8[runEnd] >= 0x80 { runEnd += 1 }
				let run = String(decoding: UnsafeBufferPointer(rebasing: utf8[plainEnd..<runEnd]), as: UTF8.self)
				bytes.append(contentsOf: run.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).utf8)
				position = runEnd
			}
		}
	}
}

// MARK: - Derived data
private extension SourceAppsIndex {
	/// What is computed from the sources, each part once, on first use.
	/// Read from the main thread and from `prepareSearch`: the lock makes the
	/// second one wait for the first.
	final class Derived: @unchecked Sendable {
		struct Search {
			/// Every searchable field of every app, folded, in one buffer: a
			/// keystroke is one scan of it.
			var blob: [UInt8] = []
			/// Start of each app in the blob, end of its name, end of its developer and ID.
			var starts: [Int] = []
			var nameEnds: [Int] = []
			var idEnds: [Int] = []
			
			mutating func append(_ app: ASRepository.App) {
				// Name first, then developer and bundle ID, then the texts: the
				// first match of an app tells how relevant it is.
				starts.append(blob.count)
				_append(app.name)
				nameEnds.append(blob.count)
				_append(app.developer)
				_append(app.id)
				idEnds.append(blob.count)
				_append(app.subtitle)
				_append(app.description)
				_append(app.localizedDescription)
				blob.append(0)
			}
			
			private mutating func _append(_ field: String?) {
				guard let field, !field.isEmpty else { return }
				SourceAppsIndex.appendFolded(field, to: &blob)
				blob.append(0)
			}
			
			mutating func append(_ other: Search) {
				let offset = blob.count
				blob.append(contentsOf: other.blob)
				starts.append(contentsOf: other.starts.lazy.map { $0 + offset })
				nameEnds.append(contentsOf: other.nameEnds.lazy.map { $0 + offset })
				idEnds.append(contentsOf: other.idEnds.lazy.map { $0 + offset })
			}
		}
		
		private let _sources: [ASRepository]
		private let _lock = NSLock()
		private var _search: Search?
		private var _nameKeys: [String]?
		private var _dates: [Date]?
		private var _namesAscending: [Int]?
		private var _namesDescending: [Int]?
		private var _datesAscending: [Int]?
		private var _datesDescending: [Int]?
		
		init(sources: [ASRepository]) {
			_sources = sources
		}
		
		var search: Search {
			_once(\._search) {
				let parts = _concurrently { apps -> Search in
					var part = Search()
					for app in apps { part.append(app) }
					return part
				}
				var all = Search()
				all.blob.reserveCapacity(parts.reduce(0) { $0 + $1.blob.count })
				for part in parts { all.append(part) }
				return all
			}
		}
		
		/// Case- and accent-insensitive keys, compared bytewise: same order as the
		/// localized comparison for app names, about 15x faster on 10,000 apps.
		var nameKeys: [String] {
			_once(\._nameKeys) {
				_concurrently { apps in
					apps.map { app -> String in
						var key: [UInt8] = []
						SourceAppsIndex.appendFolded((app.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines), to: &key)
						return String(decoding: key, as: UTF8.self)
					}
				}.flatMap { $0 }
			}
		}
		
		var dates: [Date] {
			_once(\._dates) {
				_concurrently { apps in apps.map { $0.currentDate?.date ?? .distantPast } }.flatMap { $0 }
			}
		}
		
		// Positions of all the apps, sorted. Equal names or dates keep the order
		// of the source both ways, so one is not the reverse of the other.
		var namesAscending: [Int] { let keys = nameKeys; return _once(\._namesAscending) { keys.indices.sorted { keys[$0] < keys[$1] } } }
		var namesDescending: [Int] { let keys = nameKeys; return _once(\._namesDescending) { keys.indices.sorted { keys[$0] > keys[$1] } } }
		var datesAscending: [Int] { let dates = dates; return _once(\._datesAscending) { dates.indices.sorted { dates[$0] < dates[$1] } } }
		var datesDescending: [Int] { let dates = dates; return _once(\._datesDescending) { dates.indices.sorted { dates[$0] > dates[$1] } } }
		
		private func _once<Value>(_ stored: ReferenceWritableKeyPath<Derived, Value?>, _ build: () -> Value) -> Value {
			_lock.lock()
			defer { _lock.unlock() }
			if let value = self[keyPath: stored] { return value }
			let value = build()
			self[keyPath: stored] = value
			return value
		}
		
		/// Runs `body` on slices of the apps, on every core; the results are in
		/// the order of the apps.
		private func _concurrently<Part>(_ body: (ArraySlice<ASRepository.App>) -> Part) -> [Part] {
			let size = 512
			var slices: [(source: Int, range: Range<Int>)] = []
			for (source, repository) in _sources.enumerated() {
				for start in stride(from: 0, to: repository.apps.count, by: size) {
					slices.append((source, start..<min(start + size, repository.apps.count)))
				}
			}
			guard !slices.isEmpty else { return [] }
			return [Part](unsafeUninitializedCapacity: slices.count) { buffer, count in
				// Each iteration writes its own element.
				nonisolated(unsafe) let parts = buffer.baseAddress!
				let slices = slices
				DispatchQueue.concurrentPerform(iterations: slices.count) { index in
					let slice = slices[index]
					(parts + index).initialize(to: body(_sources[slice.source].apps[slice.range]))
				}
				count = slices.count
			}
		}
	}
}
