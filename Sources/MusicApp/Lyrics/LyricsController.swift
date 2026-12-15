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
    private let client: any LyricSearching
    /// Bumped on every async lookup; a result carrying a stale generation is
    /// dropped so fast track changes never show the previous track's lyrics.
    private var generation = 0

    init(cache: LyricsCache, client: any LyricSearching = NetEaseClient()) {
        self.cache = cache
        self.client = client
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
        Task { [weak self] in
            guard let self else { return }

            if let local = await LyricsResolver.resolveLocal(for: track) {
                guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                self.cache.keep(local, for: track)
                self.document = local
                self.status = .loaded
                return
            }

            if let cached = self.cache.record(for: track, manualOnly: false)?.document() {
                guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                self.cache.keep(cached, for: track)
                self.document = cached
                self.status = .loaded
                return
            }

            if self.cache.isNotFound(track) || self.cache.recentFailure(for: track) {
                guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                self.status = .empty
                return
            }

            // Online auto-fetch: artist > album > title matching with ordered
            // fallback queries, capped at 4 lyric fetches per track.
            let queries = NetEaseRanking.searchQueries(title: track.title, artist: track.artist, album: track.album)
            var attempted = Set<Int>()
            var fetchBudget = 4
            var loaded = false
            do {
                for query in queries {
                    guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                    let results = try await self.client.search(query: query, limit: 10)
                    guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                    let ranked = NetEaseRanking.rank(results, title: track.title, artist: track.artist,
                                                    album: track.album, duration: track.duration)
                        .filter {
                            NetEaseRanking.isConfident($0, title: track.title, artist: track.artist,
                                                      album: track.album, duration: track.duration)
                        }
                    for candidate in ranked {
                        guard fetchBudget > 0 else { break }
                        guard attempted.insert(candidate.id).inserted else { continue }
                        fetchBudget -= 1
                        guard let text = try? await self.client.fetchLyric(id: candidate.id),
                              let doc = LRC.parse(text, source: .netEase(id: candidate.id, title: candidate.title, artist: candidate.artist)) else {
                            continue
                        }
                        guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                        self.cache.keep(doc, for: track)
                        self.document = doc
                        self.status = .loaded
                        self.cache.save(LyricCacheRecord(
                            key: LyricsCache.key(for: track),
                            title: track.title,
                            artist: track.artist,
                            source: "netEase",
                            netEaseID: candidate.id,
                            manual: false,
                            text: text,
                            updatedAt: Date()))
                        loaded = true
                        break
                    }
                    if loaded || fetchBudget == 0 { break }
                }
                guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                if !loaded {
                    self.cache.markNotFound(for: track)
                    self.status = .empty
                }
            } catch {
                guard gen == self.generation, self.activeTrack?.id == track.id else { return }
                self.cache.markFailed(for: track)
                self.status = .empty
            }
        }
    }

    /// Resets the manual-search sheet's state before it is shown.
    func prepareSearch() {
        candidates = []
        searchError = nil
    }

    /// Runs a manual search against the active track and stores ranked results.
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
        do {
            let results = try await client.search(query: query, limit: 10)
            guard gen == generation, activeTrack?.id == track.id else { return }
            candidates = NetEaseRanking.rank(results, title: track.title, artist: track.artist,
                                             album: track.album, duration: track.duration)
        } catch {
            guard gen == generation, activeTrack?.id == track.id else { return }
            candidates = []
            searchError = "搜索失败，请检查网络后重试"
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
        do {
            guard let text = try await client.fetchLyric(id: candidate.id) else {
                guard gen == generation, activeTrack?.id == track.id else { return }
                searchError = "这首歌没有可用歌词"
                return
            }
            guard gen == generation, activeTrack?.id == track.id else { return }
            guard let doc = LRC.parse(text, source: .netEase(id: candidate.id, title: candidate.title, artist: candidate.artist)) else {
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
                source: "netEase",
                netEaseID: candidate.id,
                manual: true,
                text: text,
                updatedAt: Date()))
            isSearchSheetPresented = false
        } catch {
            guard gen == generation, activeTrack?.id == track.id else { return }
            searchError = "获取歌词失败，请稍后重试"
        }
    }
}
