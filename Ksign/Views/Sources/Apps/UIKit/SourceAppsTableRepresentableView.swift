//
//  SourceAppsTableView.swift
//  Feather
//
//  Created by samara on 3.05.2025.
//

import SwiftUI
import AltSourceKit

// MARK: - Representable
struct SourceAppsTableRepresentableView: UIViewRepresentable {
    var sources: [ASRepository]
    var revision: Int = 0
    @Binding var searchText: String
    @Binding var sortOption: SourceAppsView.SortOption
    @Binding var sortAscending: Bool
    var presenceFilter: AppPresenceStore.Filter = .all
    /// Changes when what is installed changes, while a filter is on.
    var presenceRevision: Int = 0
    var onSelect: (SourceAppsView.SourceAppRoute) -> Void
    var onSelectNews: (ASRepository.News) -> Void = { _ in }
    
    func makeUIView(context: Context) -> UITableView {
        let tableView = UITableView(frame: .zero, style: .plain)
        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "AppCell")
        tableView.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: "SectionHeader")
        
        if #available(iOS 17, *) {
            tableView.allowsSelection = true
        } else {
            tableView.allowsSelection = false
        }
        
        context.coordinator.updateNewsHeader(in: tableView, onSelectNews: onSelectNews)
        
        tableView.alpha = 0
        
        UIView.transition(with: tableView,  duration: 0.5, options: [.transitionCrossDissolve], animations: {
            tableView.alpha = 1
        }, completion: nil)
        
        return tableView
    }
    
    func updateUIView(_ tableView: UITableView, context: Context) {
        context.coordinator.uiTableView = tableView
        
        let sourcesChanged = context.coordinator.revision != revision
        let searchChanged = context.coordinator.searchText != searchText
        let sortOptionChanged = context.coordinator.sortOption != sortOption
        let sortDirectionChanged = context.coordinator.sortAscending != sortAscending
        let filterChanged = context.coordinator.presenceFilter != presenceFilter
            || context.coordinator.presenceRevision != presenceRevision
        context.coordinator.presenceFilter = presenceFilter
        context.coordinator.presenceRevision = presenceRevision
        
        context.coordinator.revision = revision
        context.coordinator.sources = sources
        context.coordinator.searchText = searchText
        context.coordinator.sortOption = sortOption
        context.coordinator.sortAscending = sortAscending
        
        if sourcesChanged {
            context.coordinator.updateNewsHeader(in: tableView, onSelectNews: onSelectNews)
        }
        
        if sourcesChanged {
            context.coordinator.reloadEntries()
        }
        
        if sourcesChanged || searchChanged || sortOptionChanged || sortDirectionChanged || filterChanged {
            context.coordinator.invalidateCache()
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(
            sources: sources,
            searchText: searchText,
            sortOption: sortOption,
            sortAscending: sortAscending,
            onSelect: onSelect
        )
    }
}

// MARK: - Representable Extension: Coordinator
extension SourceAppsTableRepresentableView { class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
    var sources: [ASRepository]
    var revision: Int = -1
    var searchText: String
    var sortOption: SourceAppsView.SortOption
    var sortAscending: Bool
    var presenceFilter: AppPresenceStore.Filter = .all
    var presenceRevision = 0
    let onSelect: (SourceAppsView.SourceAppRoute) -> Void
    private var newsHeader: UIHostingController<SourceNewsView>?

    func updateNewsHeader(in tableView: UITableView, onSelectNews: @escaping (ASRepository.News) -> Void) {
        guard sources.count == 1, let news = sources.first?.news, !news.isEmpty else {
            tableView.tableHeaderView = nil
            newsHeader = nil
            return
        }
        let rootView = SourceNewsView(news: news, onSelect: onSelectNews)
        let header = newsHeader ?? UIHostingController(rootView: rootView)
        header.rootView = rootView
        header.view.backgroundColor = .clear
        header.view.autoresizingMask = [.flexibleWidth]
        // The table already insets its content: safe-area insets arriving
        // after the first layout shifted the cards once they were on screen.
        if #available(iOS 16.4, *) {
            header.safeAreaRegions = []
        }
        let width = tableView.bounds.width > 0 ? tableView.bounds.width : UIScreen.main.bounds.width
        // Laid out at its final size before it is shown, outside any animation.
        UIView.performWithoutAnimation {
            header.view.frame = CGRect(x: 0, y: 0, width: width, height: 161)
            header.view.layoutIfNeeded()
            if tableView.tableHeaderView !== header.view {
                tableView.tableHeaderView = header.view
            }
        }
        newsHeader = header
    }

    
    typealias Entry = (source: ASRepository, app: ASRepository.App)
    
    /// 8 bytes per app instead of a 520-byte copy of the source and the app:
    /// on a 10,885-app source each list (all, sorted, sections) was ~5.7 MB.
    struct Ref {
        let source: Int32
        let app: Int32
    }
    
    private var _groupedAppsByNameFirstLetter: [String: [Ref]] = [:]
    private var _groupedAppsByDate: [String: [Ref]] = [:]
    private var _sortedSectionTitles: [String] = []
    
    private var _cachedSortedApps: [Ref] = []
    weak var uiTableView: UITableView?
    
    // Built once per sources revision, not on every keystroke or sort change.
    private var _entries: [Ref] = []
    private var _nameKeys: [String]?
    private var _dates: [Date]?
    private var _searchBlob: [UInt8] = []
    private var _searchStarts: [Int] = []
    /// End of the name, then of the developer and bundle ID, for each app in the blob.
    private var _searchNameEnds: [Int] = []
    private var _searchIDEnds: [Int] = []
    private var _searchIndexValid = false
    
    /// Also true for an empty result (a filter with no match), so it is not
    /// recomputed on every table callback.
    private var _sortedAppsValid = false
    private var _sortedApps: [Ref] {
        if _sortedAppsValid {
            return _cachedSortedApps
        }
        _cachedSortedApps = _calculateSortedApps()
        _sortedAppsValid = true
        return _cachedSortedApps
    }
    
    init(
        sources: [ASRepository],
        searchText: String,
        sortOption: SourceAppsView.SortOption,
        sortAscending: Bool,
        onSelect: @escaping (SourceAppsView.SourceAppRoute) -> Void
    ) {
        self.sources = sources
        self.searchText = searchText
        self.sortOption = sortOption
        self.sortAscending = sortAscending
        self.onSelect = onSelect
        super.init()
        reloadEntries()
        
        if sortOption != .default {
            invalidateCache()
        }
    }
    
    /// Call when `sources` changes.
    func reloadEntries() {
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
        _searchBlob = []
        _searchStarts = []
        _searchNameEnds = []
        _searchIDEnds = []
        _searchIndexValid = false
    }
    
    private static func _fold(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
    
    /// Case- and accent-insensitive keys, compared bytewise: same order as the
    /// localized comparison for app names, about 15x faster on 10,000 apps.
    private var _sortKeys: [String] {
        if let keys = _nameKeys { return keys }
        var keys: [String] = []
        keys.reserveCapacity(_entries.count)
        _forEachApp { keys.append(Self._fold(($0.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines))) }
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
    
    /// Every searchable field of every app, folded once into one byte buffer.
    /// A keystroke is then a `memmem` scan (about 300x faster than calling
    /// `localizedCaseInsensitiveContains` on four fields of every app).
    private func _buildSearchIndex() {
        var blob: [UInt8] = []
        var starts: [Int] = []
        var nameEnds: [Int] = []
        var idEnds: [Int] = []
        starts.reserveCapacity(_entries.count)
        nameEnds.reserveCapacity(_entries.count)
        idEnds.reserveCapacity(_entries.count)
        func append(_ field: String?) {
            guard let field, !field.isEmpty else { return }
            blob.append(contentsOf: Self._fold(field).utf8)
            blob.append(0)
        }
        // Name first, then developer and bundle ID, then the texts: the first
        // match of an app tells how relevant it is.
        _forEachApp { app in
            starts.append(blob.count)
            append(app.name)
            nameEnds.append(blob.count)
            append(app.developer)
            append(app.id)
            idEnds.append(blob.count)
            append(app.subtitle)
            append(app.description)
            append(app.localizedDescription)
            blob.append(0)
        }
        _searchBlob = blob
        _searchStarts = starts
        _searchNameEnds = nameEnds
        _searchIDEnds = idEnds
        _searchIndexValid = true
    }
    
    /// Matching apps in `_entries` order, with how well each matched:
    /// 0 name starts with the text, 1 a word of the name does, 2 the name
    /// contains it, 3 developer or bundle ID, 4 subtitle or description.
    private func _matchingIndices() -> (indices: [Int], ranks: [UInt8]) {
        let needle = Array(Self._fold(searchText.trimmingCharacters(in: .whitespacesAndNewlines)).utf8)
        guard !needle.isEmpty else { return (Array(_entries.indices), []) }
        if !_searchIndexValid { _buildSearchIndex() }
        
        let starts = _searchStarts
        let nameEnds = _searchNameEnds
        let idEnds = _searchIDEnds
        var hits: [Int] = []
        var ranks: [UInt8] = []
        _searchBlob.withUnsafeBufferPointer { haystack in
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
                    let start = starts[entry]
                    let rank: UInt8
                    if offset >= idEnds[entry] {
                        rank = 4
                    } else if offset >= nameEnds[entry] {
                        rank = 3
                    } else if offset == start {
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
    
    /// Visits every app in `_entries` order without copying the arrays.
    @inline(__always)
    private func _forEachApp(_ body: (ASRepository.App) -> Void) {
        for source in sources {
            for app in source.apps { body(app) }
        }
    }
    
    private func _entry(_ ref: Ref) -> Entry {
        let source = sources[Int(ref.source)]
        return (source, source.apps[Int(ref.app)])
    }
    
    private func _entry(at indexPath: IndexPath) -> Entry {
        let ref: Ref
        switch sortOption {
        case .default: ref = _sortedApps[indexPath.row]
        case .name: ref = _groupedAppsByNameFirstLetter[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        case .date: ref = _groupedAppsByDate[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        }
        return _entry(ref)
    }
    
    private func _calculateSortedApps() -> [Ref] {
        var (matched, ranks) = _matchingIndices()
        if presenceFilter != .all {
            // Installed / Updates / Not downloaded: from what is already known,
            // no lookup per app.
            let store = AppPresenceStore.shared
            var keptRanks: [UInt8] = []
            var kept: [Int] = []
            for (position, index) in matched.enumerated() where store.matches(presenceFilter, _entry(_entries[index]).app) {
                kept.append(index)
                if !ranks.isEmpty { keptRanks.append(ranks[position]) }
            }
            matched = kept
            ranks = keptRanks
        }
        
        switch sortOption {
        case .default:
            _groupedAppsByDate = [:]
            _groupedAppsByNameFirstLetter = [:]
            _sortedSectionTitles = []
            let ordered = sortAscending ? matched : matched.reversed()
            guard !ranks.isEmpty else { return ordered.map { _entries[$0] } }
            // Best matches first (name before description), source order kept
            // inside each group: a stable counting sort, linear in the hits.
            let orderedRanks = sortAscending ? ranks : ranks.reversed()
            var buckets = [[Ref]](repeating: [], count: 5)
            for (index, rank) in zip(ordered, orderedRanks) {
                buckets[Int(rank)].append(_entries[index])
            }
            return Array(buckets.joined())
        case .date:
            let dates = _appDates
            let order = matched.sorted { sortAscending ? dates[$0] < dates[$1] : dates[$0] > dates[$1] }
            
            let formatter = DateFormatter()
            formatter.dateFormat = "MMMM d, yyyy"
            
            // Sorted by date, so each day is one run: compute its start and title
            // once per day instead of once per app.
            var grouped: [String: [Ref]] = [:]
            var titles: [String] = []
            var dayStart = Date.distantFuture
            var dayEnd = Date.distantPast
            var title = ""
            for index in order {
                let date = dates[index]
                if !(date >= dayStart && date < dayEnd) {
                    dayStart = date.stripTime()
                    dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
                    title = formatter.string(from: dayStart)
                    if grouped[title] == nil { titles.append(title) }
                }
                grouped[title, default: []].append(_entries[index])
            }
            
            _groupedAppsByDate = grouped
            // Sections run opposite to the apps inside them, as before.
            _sortedSectionTitles = titles.reversed()
            return order.map { _entries[$0] }
        case .name:
            let keys = _sortKeys
            let order = matched.sorted { sortAscending ? keys[$0] < keys[$1] : keys[$0] > keys[$1] }
            var grouped: [String: [Ref]] = [:]
            for index in order {
                // Folded keys are lowercase: a-z become sections A-Z, the rest "#".
                let first = keys[index].utf8.first ?? 0
                let title = (97...122).contains(first) ? String(UnicodeScalar(first - 32)) : "#"
                grouped[title, default: []].append(_entries[index])
            }
            _groupedAppsByNameFirstLetter = grouped
            _sortedSectionTitles = grouped.keys.sorted(by: {
                if $0 == "#" { return false }
                if $1 == "#" { return true }
                return sortAscending ? $0 < $1 : $0 > $1
            })
            return order.map { _entries[$0] }
        }
    }
    
    func invalidateCache() {
        _cachedSortedApps = _calculateSortedApps()
        _sortedAppsValid = true
        if let tableView = uiTableView {
            UIView.transition(with: tableView, duration: 0.3, options: [.transitionCrossDissolve], animations: {
                tableView.reloadData()
            })
        }
    }
    
    // MARK: TableView
    
    func numberOfSections(in tableView: UITableView) -> Int {
        switch sortOption {
        case .default: 1
        case .name, .date: _sortedSectionTitles.count
        }
    }
    
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sortOption {
        case .default: _sortedApps.count
        case .name: _groupedAppsByNameFirstLetter[_sortedSectionTitles[section]]?.count ?? 0
        case .date: _groupedAppsByDate[_sortedSectionTitles[section]]?.count ?? 0
        }
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "AppCell", for: indexPath)
        let entry = _entry(at: indexPath)

        cell.contentConfiguration = UIHostingConfiguration {
            SourceAppsCellView(source: entry.source, app: entry.app)
        }
        return cell
    }
    
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if #available(iOS 17, *) {
            tableView.deselectRow(at: indexPath, animated: true)
            
            let entry = _entry(at: indexPath)
            
            onSelect(SourceAppsView.SourceAppRoute(source: entry.source, app: entry.app))
        }
    }
    
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let headerView = tableView.dequeueReusableHeaderFooterView(withIdentifier: "SectionHeader")
        let title: String
        
        switch sortOption {
        case .default: title = .localized("%lld Apps", arguments: _sortedApps.count)
        case .name, .date: title = _sortedSectionTitles[section]
        }
        
        headerView?.contentConfiguration = UIHostingConfiguration {
            HStack {
                Text(verbatim: title)
                Spacer()
            }
            .font(.headline)
            .padding(.vertical, 2)
        }
        
        return headerView
    }
    
    func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        sortOption == .name ? _sortedSectionTitles : nil
    }
    
    func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        _sortedSectionTitles.firstIndex(of: title) ?? 0
    }
    
    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        let entry = _entry(at: indexPath)
        
        return UIContextMenuConfiguration(
            identifier: nil,
            previewProvider: nil
        ) { _ in
            let versionsMenu = UIMenu(
                title: .localized("Copy Download URLs"),
                image: UIImage(systemName: "list.bullet"),
                children: self._contextActions(for: entry.app, with: { version in
                    UIPasteboard.general.string = version?.absoluteString
                }, image: UIImage(systemName: "doc.on.clipboard"))
            )
            
            let downloadsMenu = UIMenu(
                title: .localized("Previous Versions"),
                image: UIImage(systemName: "square.and.arrow.down.on.square"),
                children: self._contextActions(for: entry.app, with: { version in
                    if let url = version {
                        _ = DownloadManager.shared.startDownload(
                            from: url,
                            id: entry.app.currentUniqueId
                        )
                    }
                }, image: UIImage(systemName: "arrow.down"))
            )
            
            // Open / Install / Sign / Download again / Copy identifier, first.
            let storeActions = AppPresenceStore.shared.menuItems(for: entry.app).map { item in
                UIAction(title: item.title, image: UIImage(systemName: item.systemImage)) { _ in item.action() }
            }
            let storeMenu = UIMenu(options: .displayInline, children: storeActions)
            
            return UIMenu(children: [storeMenu, downloadsMenu, versionsMenu])
        }
    }
    
    // MARK: Actions
    
    private func _contextActions(
        for app: ASRepository.App,
        with action: @escaping (URL?) -> Void,
        image: UIImage?
    ) -> [UIAction] {
        if let versions = app.versions, !versions.isEmpty {
            return versions.map { version in
                UIAction(
                    title: version.version,
                    image: image
                ) { _ in
                    action(version.downloadURL)
                }
            }
        } else {
            return [
                UIAction(
                    title: app.currentVersion ?? "",
                    image: image
                ) { _ in
                    action(app.currentDownloadUrl)
                }
            ]
        }
    }
}}

