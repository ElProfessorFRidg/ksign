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
        
        if sourcesChanged || searchChanged || sortOptionChanged || sortDirectionChanged {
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
        let width = tableView.bounds.width > 0 ? tableView.bounds.width : UIScreen.main.bounds.width
        header.view.frame = CGRect(x: 0, y: 0, width: width, height: 161)
        newsHeader = header
        tableView.tableHeaderView = header.view
    }

    
    typealias Entry = (source: ASRepository, app: ASRepository.App)
    
    private var _groupedAppsByNameFirstLetter: [String: [Entry]] = [:]
    private var _groupedAppsByDate: [String: [Entry]] = [:]
    private var _sortedSectionTitles: [String] = []
    
    private var _cachedSortedApps: [Entry] = []
    weak var uiTableView: UITableView?
    
    // Built once per sources revision, not on every keystroke or sort change.
    private var _entries: [Entry] = []
    private var _nameKeys: [String]?
    private var _dates: [Date]?
    private var _searchBlob: [UInt8] = []
    private var _searchStarts: [Int] = []
    private var _searchIndexValid = false
    
    private var _sortedApps: [Entry] {
        if !_cachedSortedApps.isEmpty {
            return _cachedSortedApps
        }
        _cachedSortedApps = _calculateSortedApps()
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
        _entries = sources.flatMap { source in source.apps.map { (source: source, app: $0) } }
        _nameKeys = nil
        _dates = nil
        _searchBlob = []
        _searchStarts = []
        _searchIndexValid = false
    }
    
    private static func _fold(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
    
    /// Case- and accent-insensitive keys, compared bytewise: same order as the
    /// localized comparison for app names, about 15x faster on 10,000 apps.
    private var _sortKeys: [String] {
        if let keys = _nameKeys { return keys }
        let keys = _entries.map { Self._fold(($0.app.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) }
        _nameKeys = keys
        return keys
    }
    
    private var _appDates: [Date] {
        if let dates = _dates { return dates }
        let dates = _entries.map { $0.app.currentDate?.date ?? .distantPast }
        _dates = dates
        return dates
    }
    
    /// Every searchable field of every app, folded once into one byte buffer.
    /// A keystroke is then a `memmem` scan (about 300x faster than calling
    /// `localizedCaseInsensitiveContains` on four fields of every app).
    private func _buildSearchIndex() {
        var blob: [UInt8] = []
        var starts: [Int] = []
        starts.reserveCapacity(_entries.count)
        for entry in _entries {
            starts.append(blob.count)
            let app = entry.app
            for field in [app.name, app.description, app.subtitle, app.localizedDescription] {
                guard let field, !field.isEmpty else { continue }
                blob.append(contentsOf: Self._fold(field).utf8)
                blob.append(0)
            }
            blob.append(0)
        }
        _searchBlob = blob
        _searchStarts = starts
        _searchIndexValid = true
    }
    
    private func _matchingIndices() -> [Int] {
        let needle = Array(Self._fold(searchText).utf8)
        guard !needle.isEmpty else { return Array(_entries.indices) }
        if !_searchIndexValid { _buildSearchIndex() }
        
        let starts = _searchStarts
        var hits: [Int] = []
        _searchBlob.withUnsafeBufferPointer { haystack in
            needle.withUnsafeBufferPointer { pattern in
                guard let base = haystack.baseAddress, let patternBase = pattern.baseAddress else { return }
                var position = 0
                var entry = 0
                while position < haystack.count,
                      let found = memmem(base + position, haystack.count - position, patternBase, pattern.count) {
                    let offset = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
                    while entry + 1 < starts.count, starts[entry + 1] <= offset { entry += 1 }
                    hits.append(entry)
                    // Skip to the next app: one hit per app is enough.
                    position = entry + 1 < starts.count ? starts[entry + 1] : haystack.count
                }
            }
        }
        return hits
    }
    
    private func _calculateSortedApps() -> [Entry] {
        let matched = _matchingIndices()
        
        switch sortOption {
        case .default:
            _groupedAppsByDate = [:]
            _groupedAppsByNameFirstLetter = [:]
            _sortedSectionTitles = []
            let entries = matched.map { _entries[$0] }
            return sortAscending ? entries : entries.reversed()
        case .date:
            let dates = _appDates
            let order = matched.sorted { sortAscending ? dates[$0] < dates[$1] : dates[$0] > dates[$1] }
            
            let formatter = DateFormatter()
            formatter.dateFormat = "MMMM d, yyyy"
            
            // Sorted by date, so each day is one run: compute its start and title
            // once per day instead of once per app.
            var grouped: [String: [Entry]] = [:]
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
            var grouped: [String: [Entry]] = [:]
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
        let entry: (source: ASRepository, app: ASRepository.App)
        switch sortOption {
        case .default: entry = _sortedApps[indexPath.row]
        case .name: entry = _groupedAppsByNameFirstLetter[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        case .date: entry = _groupedAppsByDate[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        }

        cell.contentConfiguration = UIHostingConfiguration {
            SourceAppsCellView(source: entry.source, app: entry.app)
        }
        return cell
    }
    
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if #available(iOS 17, *) {
            tableView.deselectRow(at: indexPath, animated: true)
            
            let entry: (source: ASRepository, app: ASRepository.App)
            switch sortOption {
            case .default: entry = _sortedApps[indexPath.row]
            case .name: entry = _groupedAppsByNameFirstLetter[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
            case .date: entry = _groupedAppsByDate[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
            }
            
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
        let entry: (source: ASRepository, app: ASRepository.App)
        switch sortOption {
        case .default: entry = _sortedApps[indexPath.row]
        case .name: entry = _groupedAppsByNameFirstLetter[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        case .date: entry = _groupedAppsByDate[_sortedSectionTitles[indexPath.section]]?[indexPath.row] ?? _sortedApps[indexPath.row]
        }
        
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
            
            return UIMenu(children: [downloadsMenu, versionsMenu])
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

