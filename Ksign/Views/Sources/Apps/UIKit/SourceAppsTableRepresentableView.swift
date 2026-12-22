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
    /// Changes with the content of `sources`; read at the same time as them.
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
        let coordinator = context.coordinator
        coordinator.uiTableView = tableView
        
        let sourcesChanged = coordinator.revision != revision
        let searchChanged = coordinator.searchText != searchText
        let changed = sourcesChanged
            || searchChanged
            || coordinator.sortOption != sortOption
            || coordinator.sortAscending != sortAscending
            || coordinator.presenceFilter != presenceFilter
            || coordinator.presenceRevision != presenceRevision
        guard changed else { return }
        
        coordinator.revision = revision
        coordinator.searchText = searchText
        coordinator.sortOption = sortOption
        coordinator.sortAscending = sortAscending
        coordinator.presenceFilter = presenceFilter
        coordinator.presenceRevision = presenceRevision
        
        coordinator.reload(sources: sourcesChanged ? sources : nil, isTyping: searchChanged)
        if sourcesChanged {
            coordinator.updateNewsHeader(in: tableView, onSelectNews: onSelectNews)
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
    /// The apps and what is derived from them; replaced as a whole.
    private var _index: SourceAppsIndex
    /// What the table shows, made from `_index`.
    private var _sections: [SourceAppsIndex.Section] = []
    /// Nil until the first update.
    var revision: Int?
    var searchText: String
    var sortOption: SourceAppsView.SortOption
    var sortAscending: Bool
    var presenceFilter: AppPresenceStore.Filter = .all
    var presenceRevision = 0
    let onSelect: (SourceAppsView.SourceAppRoute) -> Void
    private var newsHeader: UIHostingController<SourceNewsView>?

    func updateNewsHeader(in tableView: UITableView, onSelectNews: @escaping (ASRepository.News) -> Void) {
        guard _index.sources.count == 1, let news = _index.sources.first?.news, !news.isEmpty else {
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
    
    weak var uiTableView: UITableView?
    
    init(
        sources: [ASRepository],
        searchText: String,
        sortOption: SourceAppsView.SortOption,
        sortAscending: Bool,
        onSelect: @escaping (SourceAppsView.SourceAppRoute) -> Void
    ) {
        self._index = SourceAppsIndex(sources: sources)
        self.searchText = searchText
        self.sortOption = sortOption
        self.sortAscending = sortAscending
        self.onSelect = onSelect
        super.init()
    }
    
    /// Computes the list again, from new `sources` if given, and shows it.
    /// The table's data and its rows change in the same step: UIKit never asks
    /// for a row of the old list in the new one.
    /// - Parameter isTyping: shows the results at once, from the best match; the
    ///   fade used otherwise lasted longer than the time between two letters.
    func reload(sources: [ASRepository]?, isTyping: Bool) {
        let index = sources.map(SourceAppsIndex.init(sources:)) ?? _index
        if sources != nil { index.prepareSearch() }
        let order: SourceAppsIndex.Order
        switch sortOption {
        case .default: order = .source
        case .name: order = .name
        case .date: order = .date
        }
        // Installed / Updates / Not downloaded: from what is already known,
        // no lookup per app.
        let filter = presenceFilter
        let sections = index.sections(
            search: searchText,
            order: order,
            ascending: sortAscending,
            filter: filter == .all ? nil : { AppPresenceStore.shared.matches(filter, $0) }
        )
        
        guard let tableView = uiTableView else {
            _index = index
            _sections = sections
            return
        }
        let show = {
            self._index = index
            self._sections = sections
            tableView.reloadData()
        }
        if isTyping {
            UIView.performWithoutAnimation {
                show()
                tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
            }
        } else {
            UIView.transition(with: tableView, duration: 0.3, options: [.transitionCrossDissolve], animations: show)
        }
    }
    
    /// Nil for a row that is no longer in the list.
    private func _entry(at indexPath: IndexPath) -> SourceAppsIndex.Entry? {
        guard
            _sections.indices.contains(indexPath.section),
            _sections[indexPath.section].refs.indices.contains(indexPath.row)
        else { return nil }
        return _index.entry(_sections[indexPath.section].refs[indexPath.row])
    }
    
    // MARK: TableView
    
    func numberOfSections(in tableView: UITableView) -> Int {
        _sections.count
    }
    
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        _sections[section].refs.count
    }
    
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "AppCell", for: indexPath)
        guard let entry = _entry(at: indexPath) else { return cell }

        cell.contentConfiguration = UIHostingConfiguration {
            SourceAppsCellView(source: entry.source, app: entry.app)
        }
        return cell
    }
    
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if #available(iOS 17, *) {
            tableView.deselectRow(at: indexPath, animated: true)
            
            guard let entry = _entry(at: indexPath) else { return }
            
            onSelect(SourceAppsView.SourceAppRoute(source: entry.source, app: entry.app))
        }
    }
    
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let headerView = tableView.dequeueReusableHeaderFooterView(withIdentifier: "SectionHeader")
        let title = _sections[section].title
            ?? .localized("%lld Apps", arguments: _sections[section].refs.count)
        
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
        sortOption == .name ? _sections.compactMap(\.title) : nil
    }
    
    func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        _sections.firstIndex { $0.title == title } ?? 0
    }
    
    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let entry = _entry(at: indexPath) else { return nil }
        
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

