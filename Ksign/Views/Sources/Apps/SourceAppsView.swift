//
//  SourceAppsView.swift
//  Feather
//
//  Created by samara on 1.05.2025.
//

import SwiftUI
import AltSourceKit
import NimbleViews
import UIKit
import Combine

// MARK: - Extension: View (Enil)
extension SourceAppsView {
    enum SortOption: String, CaseIterable {
        case `default` = "default"
        case name
        case date
        
        var displayName: String {
            switch self {
            case .default:  .localized("Default")
            case .name:     .localized("Name")
            case .date:     .localized("Date")
            }
        }
    }
}

// MARK: - View
struct SourceAppsView: View {
    @AppStorage("Feather.sortOptionRawValue") private var _sortOptionRawValue: String = SortOption.default.rawValue
    @AppStorage("Feather.sortAscending") private var _sortAscending: Bool = true
    
    @State private var _sortOption: SortOption = .default
    @State private var _selectedRoute: SourceAppRoute?
    @State private var _selectedNews: ASRepository.News?
    
    @State var isLoading = true
    @State var hasLoadedOnce = false
    @State private var _searchText = ""
    @State private var _filter: AppPresenceStore.Filter = .all
    @State private var _updateCount = 0
    @State private var _presenceRevision = 0
    var fromAppStore: Bool = false
    
    private var _navigationTitle: String {
        if fromAppStore {
            return .localized("App Store")
        } else if object.count == 1 {
            return object[0].name ?? .localized("Unknown")
        } else {
            return .localized("%lld Sources", arguments: object.count)
        }
    }
    
    var object: [AltSource]
    @ObservedObject var viewModel: SourcesViewModel
    @State private var _sources: [ASRepository]?
    /// Revision of `_sources`, always set with them.
    @State private var _sourcesRevision = 0
    
    @FetchRequest(
        entity: AltSource.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
        animation: .snappy
    ) private var _allSources: FetchedResults<AltSource>
    
    // MARK: Body
    var body: some View {
        ZStack {
            if
                let _sources,
                !_sources.isEmpty
            {
                SourceAppsTableRepresentableView(
                    sources: _sources,
                    revision: _sourcesRevision,
                    searchText: $_searchText,
                    sortOption: $_sortOption,
                    sortAscending: $_sortAscending,
                    presenceFilter: _filter,
                    presenceRevision: _filter == .all ? 0 : _presenceRevision,
                    onSelect: {self._selectedRoute = $0},
                    onSelectNews: { self._selectedNews = $0 }
                )
                .ignoresSafeArea()
            } else if viewModel.isFinished, let error = _loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(.largeTitle)
                    Text(error)
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Button(.localized("Retry")) {
                        Task { await viewModel.fetchSources(_allSources, refresh: true) }
                    }
                }
                .padding()
            } else {
                if #available(iOS 17, *) {
                    ContentUnavailableView {
                        ProgressView()
                        Label(.localized("Fetching..."), systemImage: "")
                    } description: {
                        Text(.localized("Stuck? Check if you have any sources added."))
                    }
                }
                else { ProgressView() }
            }
        }
        .navigationTitle(_navigationTitle)
        .searchable(text: $_searchText, placement: .platform())
        .toolbarTitleMenu {
            if
                let _sources,
                _sources.count == 1
            {
                if let url = _sources[0].website {
                    Button(.localized("Visit Website"), systemImage: "globe") {
                        UIApplication.open(url)
                    }
                }
                
                if let url = _sources[0].patreonURL {
                    Button(.localized("Visit Patreon"), systemImage: "dollarsign.circle") {
                        UIApplication.open(url)
                    }
                }
            }
            
            Divider()
            
            Button(.localized("Copy"), systemImage: "doc.on.doc") {
                UIPasteboard.general.string = object.compactMap {
                    $0.sourceURL?.absoluteString
                }.joined(separator: "\n")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        .toolbar {
            if fromAppStore {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        SourcesView(embedded: true)
                    } label: {
                        Text(.localized("Sources"))
                    }
                }
                
                if _updateCount > 0 {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            UpdatesView()
                        } label: {
                            Label("\(_updateCount)", systemImage: "arrow.down.app")
                                .labelStyle(.titleAndIcon)
                        }
                        .accessibilityLabel(Text(.localized("Updates")))
                    }
                }
            }
            
            NBToolbarButton(
                systemImage: "arrow.trianglehead.2.counterclockwise.rotate.90",
                style: .icon,
                placement: .topBarTrailing
            ) {
                Task {
                    await viewModel.fetchSources(_allSources, refresh: true)
                }
            }
            
            NBToolbarMenu(
                systemImage: _filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill",
                style: .icon,
                placement: .topBarTrailing
            ) {
                _sortActions()
            }
        }
        .onAppear {
            _load()
            _sortOption = SortOption(rawValue: _sortOptionRawValue) ?? .default
        }
        .task {
            // Load the opened source right away (from its saved copy, then the network)
            // instead of waiting for every other source to finish.
            await viewModel.ensureLoaded(object)
        }
        .onReceive(viewModel.$revision) { _ in
            _load()
        }
        // A source added or removed can already be loaded: no revision follows.
        .onChange(of: object) { newObjects in
            _load(newObjects)
        }
        .onReceive(AppPresenceStore.shared.$updates.map(\.count).removeDuplicates()) { count in
            _updateCount = count
        }
        .onReceive(AppPresenceStore.shared.$revision.debounce(for: .milliseconds(300), scheduler: RunLoop.main)) { revision in
            // Only matters while a filter is on (Installed, Updates...).
            if _filter != .all { _presenceRevision = revision }
        }
        .onChange(of: _sortOption) { newValue in
            _sortOptionRawValue = newValue.rawValue
        }
        .navigationDestinationIfAvailable(item: $_selectedRoute) { route in
            SourceAppsDetailView(source: route.source, app: route.app)
        }
        .sheet(item: $_selectedNews) { news in
            let source = _sources?.first { $0.news?.contains(news) == true }
            let app = news.appID.flatMap { id in source?.apps.first { $0.id == id } }
            SourceNewsDetailView(news: news, app: app) {
                guard let source, let app else { return }
                _selectedNews = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    _selectedRoute = SourceAppRoute(source: source, app: app)
                }
            }
        }
        
    }
    
    private func _load(_ objects: [AltSource]? = nil) {
        let objects = objects ?? object
        _sources = objects.compactMap { viewModel.sources[$0] }
        _sourcesRevision = viewModel.revision(for: objects)
    }

    private var _loadError: String? {
        object.compactMap { source in
            source.sourceURL.flatMap { viewModel.errors[$0] }
        }.first
    }
    
    struct SourceAppRoute: Identifiable, Hashable {
        let source: ASRepository
        let app: ASRepository.App
        let id: String = UUID().uuidString
        
        // Compare routes by id only: hashing the whole source (thousands of apps
        // in big repositories) made every tap on an app slow.
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }
}

// MARK: - Extension: View (Sort)
extension SourceAppsView {
    @ViewBuilder
    private func _sortActions() -> some View {
        Section(.localized("Filter by")) {
            ForEach(SortOption.allCases, id: \.displayName) { opt in
                _sortButton(for: opt)
            }
        }
        Section(.localized("Show")) {
            Picker(.localized("Show"), selection: $_filter) {
                ForEach(AppPresenceStore.Filter.allCases, id: \.self) { filter in
                    Text(Self.filterName(filter)).tag(filter)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
    
    static func filterName(_ filter: AppPresenceStore.Filter) -> String {
        switch filter {
        case .all: .localized("All Apps")
        case .installed: .localized("Installed Apps")
        case .updates: .localized("Updates")
        case .notDownloaded: .localized("Not Downloaded")
        }
    }
    
    private func _sortButton(for option: SortOption) -> some View {
        Button {
            if _sortOption == option {
                _sortAscending.toggle()
            } else {
                _sortOption = option
                _sortAscending = true
            }
        } label: {
            HStack {
                Text(option.displayName)
                Spacer()
                if _sortOption == option {
                    Image(systemName: _sortAscending ? "chevron.up" : "chevron.down")
                }
            }
        }
    }
}

import SwiftUI

extension View {
    @ViewBuilder
    func navigationDestinationIfAvailable<Item: Identifiable & Hashable, Destination: View>(
        item: Binding<Item?>,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if #available(iOS 17, *) {
            self.navigationDestination(item: item, destination: destination)
        } else {
            self
        }
    }
}

