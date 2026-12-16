//
//  SourcesViewModel.swift
//  Feather
//

import Foundation
import AltSourceKit
import SwiftUI
import NimbleJSON
import CryptoKit

// MARK: - Disk snapshots

/// Last good JSON body of every source. A source opens instantly from this copy
/// while the network revalidates it, instead of waiting for a full download
/// and decode on every launch.
enum SourceDiskCache {
    private static let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("KsignSourceSnapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    private static func fileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
    }

    static func read(_ url: URL) -> Data? {
        try? Data(contentsOf: fileURL(for: url), options: .mappedIfSafe)
    }

    static func write(_ data: Data, for url: URL) {
        try? data.write(to: fileURL(for: url), options: .atomic)
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: url))
    }
}

// MARK: - View model

@MainActor
final class SourcesViewModel: ObservableObject {
    static let shared = SourcesViewModel()

    typealias RepositoryDataHandler = Result<ASRepository, Error>

    private struct InFlight {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let _dataService = NBFetchService()
    /// One request per URL, shared by every caller (list, opened source, App Store tab).
    private var _inFlight: [URL: InFlight] = [:]
    private var _repositories: [URL: ASRepository] = [:]
    private var _digests: [URL: SHA256Digest] = [:]
    private var _owners: [URL: Set<AltSource>] = [:]
    private var _stamps: [URL: Int] = [:]
    private var _activeLoads = 0 {
        didSet { isFinished = _activeLoads == 0 }
    }

    @Published private(set) var isFinished = true
    @Published private(set) var revision = 0
    @Published private(set) var errors: [URL: String] = [:]
    @Published var sources: [AltSource: ASRepository] = [:]

    func fetchSources(_ fetchedSources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 6) async {
        // Snapshot managed objects and URLs only on their UI context.
        let snapshot = Array(fetchedSources)
        let active = Set(snapshot)
        let urls = Set(snapshot.compactMap(\.sourceURL))

        if sources.keys.contains(where: { !active.contains($0) }) {
            sources = sources.filter { active.contains($0.key) }
            revision += 1
        }
        if errors.keys.contains(where: { !urls.contains($0) }) {
            errors = errors.filter { urls.contains($0.key) }
        }
        _owners = _owners.compactMapValues { owners in
            let kept = owners.filter { active.contains($0) }
            return kept.isEmpty ? nil : kept
        }
        for url in _repositories.keys where !urls.contains(url) {
            _repositories.removeValue(forKey: url)
            _digests.removeValue(forKey: url)
            _stamps.removeValue(forKey: url)
            SourceDiskCache.remove(url)
        }

        let needed = snapshot.filter { refresh || sources[$0] == nil }
        await _load(needed, refresh: refresh, concurrency: min(8, max(1, batchSize)))
    }

    /// Called at launch: sources are read from their saved copies and revalidated
    /// before the user opens the Sources or App Store tab.
    func preload() async {
        await _load(Storage.shared.getSources().filter { sources[$0] == nil }, refresh: false, concurrency: 6)
    }

    /// A source that was just downloaded to be added is shown without downloading it again.
    func prime(_ repository: ASRepository, data: Data, for url: URL) {
        _publish(repository, digest: SHA256.hash(data: data), for: url)
        Task.detached(priority: .utility) { SourceDiskCache.write(data, for: url) }
    }

    /// Opening a source loads it right away instead of waiting behind every other source.
    func ensureLoaded(_ objects: [AltSource]) async {
        await _load(objects.filter { sources[$0] == nil }, refresh: false, concurrency: 8)
    }

    /// Changes only when one of these sources changes, so an opened source is not
    /// reloaded every time an unrelated source finishes loading.
    func revision(for objects: [AltSource]) -> Int {
        var hasher = Hasher()
        for url in objects.compactMap(\.sourceURL) {
            hasher.combine(url)
            hasher.combine(_stamps[url] ?? 0)
        }
        return hasher.finalize()
    }

    private func _load(_ requested: [AltSource], refresh: Bool, concurrency: Int) async {
        let byURL = Dictionary(grouping: requested.filter { $0.sourceURL != nil }) { $0.sourceURL! }
        guard !byURL.isEmpty else { return }

        var assigned = sources
        var urls: [URL] = []
        for (url, owners) in byURL {
            _owners[url, default: []].formUnion(owners)
            if !refresh, let repository = _repositories[url] {
                // Already decoded for another entry with the same URL.
                for owner in owners { assigned[owner] = repository }
            } else {
                urls.append(url)
            }
        }
        if assigned.count != sources.count {
            sources = assigned
            revision += 1
        }
        guard !urls.isEmpty else { return }

        _activeLoads += 1
        defer { _activeLoads -= 1 }

        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0

            while nextIndex < min(concurrency, urls.count) {
                let task = _task(for: urls[nextIndex], refresh: refresh)
                group.addTask { await task.value }
                nextIndex += 1
            }

            // Start another source as soon as any finishes, rather than waiting
            // for the slowest member of a fixed batch.
            for await _ in group {
                if nextIndex < urls.count {
                    let task = _task(for: urls[nextIndex], refresh: refresh)
                    group.addTask { await task.value }
                    nextIndex += 1
                }
            }
        }
    }

    private func _task(for url: URL, refresh: Bool) -> Task<Void, Never> {
        if !refresh, let existing = _inFlight[url] {
            return existing.task
        }
        let id = UUID()
        let service = _dataService
        let task = Task {
            await self._fetch(url, refresh: refresh, service: service)
            if self._inFlight[url]?.id == id {
                self._inFlight.removeValue(forKey: url)
            }
        }
        _inFlight[url] = InFlight(id: id, task: task)
        return task
    }

    private func _fetch(_ url: URL, refresh: Bool, service: NBFetchService) async {
        // 1. Show the last good copy immediately (decoded off the main thread).
        if _repositories[url] == nil, let snapshot = await Self._decodeSnapshot(of: url), _repositories[url] == nil {
            _publish(snapshot.repository, digest: snapshot.digest, for: url)
        }

        // 2. Revalidate over the network. Previously loaded content stays visible on failure.
        do {
            let data = try await service.fetchData(from: url, refresh: refresh)
            let digest = SHA256.hash(data: data)
            errors.removeValue(forKey: url)
            // Unchanged source: skip a second decode and a table reload.
            if let current = _repositories[url], _digests[url] == digest {
                _assignMissingOwners(of: url, to: current)
                return
            }
            let repository = try await Self._decode(data)
            _publish(repository, digest: digest, for: url)
            Task.detached(priority: .utility) { SourceDiskCache.write(data, for: url) }
        } catch {
            errors[url] = error.localizedDescription
        }
    }

    private func _publish(_ repository: ASRepository, digest: SHA256Digest, for url: URL) {
        _repositories[url] = repository
        _digests[url] = digest
        _stamps[url, default: 0] += 1
        var updated = sources
        for owner in _owners[url] ?? [] {
            updated[owner] = repository
        }
        sources = updated
        revision += 1
    }

    private func _assignMissingOwners(of url: URL, to repository: ASRepository) {
        let missing = (_owners[url] ?? []).filter { sources[$0] == nil }
        guard !missing.isEmpty else { return }
        var updated = sources
        for owner in missing {
            updated[owner] = repository
        }
        sources = updated
        revision += 1
    }

    private nonisolated static func _decode(_ data: Data) async throws -> ASRepository {
        // Single-pass parser; JSONDecoder only for shapes it hands back.
        if let repository = ASRepository.fastDecode(data) { return repository }
        return try NBFetchService.decode(ASRepository.self, from: data)
    }

    private nonisolated static func _decodeSnapshot(of url: URL) async -> (repository: ASRepository, digest: SHA256Digest)? {
        guard
            let data = SourceDiskCache.read(url),
            let repository = ASRepository.fastDecode(data) ?? (try? NBFetchService.decode(ASRepository.self, from: data))
        else { return nil }
        return (repository, SHA256.hash(data: data))
    }
}
