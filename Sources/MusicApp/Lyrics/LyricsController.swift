import SwiftUI
import Foundation

/// Main-thread controller that owns the current track's lyrics. It walks the
/// source order (manual → demo → sidecar/embedded → disk cache → online) and
/// guards every asynchronous result with a generation counter so a slow lookup
/// from a previous track can never overwrite the current one.
@MainActor
final class LyricsController: ObservableObject {
    enum Status: Equatable { case idle, loading, loaded, empty, failed(String) }

    @Published private(set) var document: LyricDocument?
    @Published private(set) var status: Status = .idle
    @Published private(set) var candidates: [NetEaseCandidate] = []
    @Published private(set) var isSearching = false
    @Published private(set) var searchError: String?
    @Published var isSearchSheetPresented = false
    @Published private(set) var activeTrack: Track?

    private let cache: LyricsCache
    private let providers: [LyricProviderClient]
    /// Bumped on every async lookup; a result carrying a stale generation is
    /// dropped so fast track changes never show the previous track's lyrics.
    private var generation = 0

    init(cache: LyricsCache) {
        self.cache = cache
        self.providers = [
            LyricProviderClient(provider: .netEase, client: NetEaseClient()),
            LyricProviderClient(provider: .kugou, client: KugouClient()),
            LyricProviderClient(provider: .lrclib, client: LRCLIBClient())
        ]
    }

    /// Single-client initializer used by deterministic tests and callers that
    /// want to plug in one search backend.
    init(cache: LyricsCache, client: any LyricSearching) {
        self.cache = cache
        self.providers = [LyricProviderClient(provider: .netEase, client: client)]
    }

    init(cache: LyricsCache, providers: [LyricProviderClient]) {
        self.cache = cache
        self.providers = providers
    }

    /// Resolves lyrics for `track` in the source order. The synchronous sources
    /// (memory, manual record, bundled demo) resolve inline; everything slower
    /// runs in a task that re-checks the generation before committing.
    func trackChanged(_ track: Track?) {
        activeTrack = track
        candidates = []
        searchError = nil
        // The search sheet stays open across track changes.

        guard let track else {
            document = nil
            status = .idle
            return
        }

        // Instrumental titles never auto-match lyrics. An explicitly chosen
        // manual lyric still wins, but cached online lyrics must not reappear.
        if NetEaseRanking.isInstrumental(track.title) {
            if let doc = cache.record(for: track, manualOnly: true)?.document() {
                cache.keep(doc, for: track)
                document = doc
                status = .loaded
                return
            }
            document = nil
            status = .empty
            cache.markNotFound(for: track)
            return
        }

        // 1. In-memory LRU (a hit also refreshes recency).
        if let doc = cache.memoryDocument(for: track) {
            document = doc
            status = .loaded
            return
        }

        // 2. Manual disk record beats every automatic source.
        if let doc = cache.record(for: track, manualOnly: true)?.document() {
            cache.keep(doc, for: track)
            document = doc
            status = .loaded
            return
        }

        // 3. Demo lyric bundled with the track (synchronous).
        if let doc = LyricsResolver.demoDocument(for: track) {
            cache.keep(doc, for: track)
            document = doc
            status = .loaded
            return
        }

        // 4. Slower sources: sidecar/embedded, auto disk cache, then online.
        document = nil
        status = .loading
        generation &+= 1
        let gen = generation
        let trackID = track.id
        Task { [weak self] in
            guard let self else { return }

            if let local = await LyricsResolver.resolveLocal(for: track) {
                guard gen == self.generation, self.activeTrack?.id == trackID else { return }
                self.cache.keep(local, for: track)
                self.document = local
                self.status = .loaded
                return
            }

            if let cached = self.cache.record(for: track, manualOnly: false)?.document() {
                guard gen == self.generation, self.activeTrack?.id == trackID else { return }
                self.cache.keep(cached, for: track)
                self.document = cached
                self.status = .loaded
                return
            }

            if self.cache.isNotFound(track) || self.cache.recentFailure(for: track) {
                guard gen == self.generation, self.activeTrack?.id == trackID else { return }
                self.status = .empty
                return
            }

            // Online auto-fetch: artist > album > title matching with ordered
            // fallback queries. Japanese metadata prefers KuGou; every provider
            // is still tried in sequence until one returns a confident lyric.
            let order = LyricProvider.autoOrder(title: track.title, artist: track.artist)
            let orderedClients = order.compactMap { provider in
                self.providers.first { $0.provider == provider }
            }
            var anySucceeded = false
            for entry in orderedClients {
                guard gen == self.generation, self.activeTrack?.id == trackID else { return }
                do {
                    if try await self.lookup(track, using: entry, generation: gen) { return }
                    anySucceeded = true
                } catch {
                    // One source being unreachable or returning malformed data
                    // must not prevent trying the remaining sources.
                    continue
                }
            }
            guard gen == self.generation, self.activeTrack?.id == trackID else { return }
            if anySucceeded {
                self.cache.markNotFound(for: track)
            } else {
                self.cache.markFailed(for: track)
            }
            self.status = .empty
        }
    }

    /// Searches one online provider with the ordered fallback queries and saves
    /// the first parsed confident lyric. Returns true when a document was applied.
    private func lookup(_ track: Track,
                        using entry: LyricProviderClient,
                        generation gen: Int) async throws -> Bool {
        let queries = NetEaseRanking.searchQueries(title: track.title, artist: track.artist, album: track.album)
        var attempted = Set<String>()
        var fetchBudget = fetchBudget(for: entry.provider)
        var fetchError: Error?

        for query in queries {
            guard gen == generation, activeTrack?.id == track.id else { return false }
            let results = try await entry.client.search(query: query, limit: 10)
            guard gen == generation, activeTrack?.id == track.id else { return false }
            let tagged = Self.tag(results, provider: entry.provider)
            let ranked = NetEaseRanking.rank(tagged, title: track.title, artist: track.artist,
                                            album: track.album, duration: track.duration)
                .filter {
                    NetEaseRanking.isConfident($0, title: track.title, artist: track.artist,
                                              album: track.album, duration: track.duration)
                }
            for candidate in ranked {
                guard fetchBudget > 0 else { break }
                guard gen == generation, activeTrack?.id == track.id else { return false }
                guard attempted.insert(candidate.cacheKey).inserted else { continue }
                fetchBudget -= 1
                let text: String?
                do {
                    text = try await entry.client.fetchLyric(for: candidate)
                } catch {
                    fetchError = error
                    continue
                }
                guard gen == generation, activeTrack?.id == track.id else { return false }
                guard let text, let doc = LRC.parse(text, source: Self.source(for: candidate)) else { continue }
                cache.keep(doc, for: track)
                document = doc
                status = .loaded
                cache.save(LyricCacheRecord(
                    key: LyricsCache.key(for: track),
                    title: track.title,
                    artist: track.artist,
                    source: candidate.provider.rawValue,
                    netEaseID: candidate.provider == .netEase ? candidate.id : nil,
                    sourceID: candidate.providerID.isEmpty ? String(candidate.id) : candidate.providerID,
                    manual: false,
                    text: text,
                    updatedAt: Date()))
                return true
            }
            if fetchBudget == 0 { break }
        }
        if let fetchError { throw fetchError }
        return false
    }

    /// Resets the manual-search sheet's state before it is shown.
    func prepareSearch() {
        candidates = []
        searchError = nil
    }

    /// Runs a manual search across all providers and stores ranked results.
    func search(query: String) async {
        guard let track = activeTrack else { return }
        if NetEaseRanking.isInstrumental(track.title) {
            candidates = []
            searchError = nil
            return
        }
        let gen = generation
        isSearching = true
        searchError = nil
        defer { isSearching = false }

        var combined: [NetEaseCandidate] = []
        var anySucceeded = false
        await withTaskGroup(of: (LyricProvider, [NetEaseCandidate]?).self) { group in
            for entry in providers {
                let provider = entry.provider
                let client = entry.client
                group.addTask {
                    do {
                        let results = try await client.search(query: query, limit: 10)
                        return (provider, results)
                    } catch {
                        return (provider, nil)
                    }
                }
            }
            for await (provider, results) in group {
                guard let results else { continue }
                anySucceeded = true
                combined.append(contentsOf: Self.tag(results, provider: provider))
            }
        }

        guard gen == generation, activeTrack?.id == track.id else { return }
        if combined.isEmpty {
            candidates = []
            searchError = anySucceeded ? nil : "搜索失败，请检查网络后重试"
        } else {
            candidates = NetEaseRanking.rank(combined, title: track.title, artist: track.artist,
                                             album: track.album, duration: track.duration)
        }
    }

    /// Fetches and applies a manually chosen candidate, persisting it as a manual
    /// record so it is preferred over automatic sources on the next visit.
    func choose(_ candidate: NetEaseCandidate) async {
        guard let track = activeTrack else { return }
        let gen = generation
        isSearching = true
        searchError = nil
        defer { isSearching = false }
        guard let entry = providers.first(where: { $0.provider == candidate.provider }) else {
            searchError = "该歌词源当前不可用"
            return
        }
        do {
            guard let text = try await entry.client.fetchLyric(for: candidate) else {
                guard gen == generation, activeTrack?.id == track.id else { return }
                searchError = "这首歌没有可用歌词"
                return
            }
            guard gen == generation, activeTrack?.id == track.id else { return }
            guard let doc = LRC.parse(text, source: Self.source(for: candidate)) else {
                searchError = "这首歌没有可用歌词"
                return
            }
            document = doc
            status = .loaded
            cache.keep(doc, for: track)
            cache.save(LyricCacheRecord(
                key: LyricsCache.key(for: track),
                title: track.title,
                artist: track.artist,
                source: candidate.provider.rawValue,
                netEaseID: candidate.provider == .netEase ? candidate.id : nil,
                sourceID: candidate.providerID.isEmpty ? String(candidate.id) : candidate.providerID,
                manual: true,
                text: text,
                updatedAt: Date()))
            isSearchSheetPresented = false
        } catch {
            guard gen == generation, activeTrack?.id == track.id else { return }
            searchError = "获取歌词失败，请稍后重试"
        }
    }

    // MARK: - Provider helpers

    private func fetchBudget(for provider: LyricProvider) -> Int {
        switch provider {
        case .netEase:
            return 4
        case .kugou, .lrclib:
            return 2
        }
    }

    /// Tags raw results with the provider that returned them and fills in a
    /// string key when the client only carries a numeric id.
    private static func tag(_ results: [NetEaseCandidate], provider: LyricProvider) -> [NetEaseCandidate] {
        results.map { result in
            var candidate = result
            candidate.provider = provider
            if candidate.providerID.isEmpty { candidate.providerID = String(candidate.id) }
            return candidate
        }
    }

    private static func source(for candidate: NetEaseCandidate) -> LyricSource {
        switch candidate.provider {
        case .netEase:
            return .netEase(id: candidate.id, title: candidate.title, artist: candidate.artist)
        case .kugou:
            return .kugou(hash: candidate.providerID, title: candidate.title, artist: candidate.artist)
        case .lrclib:
            return .lrclib(id: candidate.id, title: candidate.title, artist: candidate.artist)
        }
    }
}
