import Foundation
import CryptoKit

/// One on-disk lyric record. The title/artist fingerprint lets a cache entry be
/// ignored when a different song appears at the same file path.
struct LyricCacheRecord: Codable, Equatable {
    var key: String
    var title: String
    var artist: String
    /// Serialized `LyricSource` kind: "netEase", "kugou", "lrclib", "demo",
    /// "sidecar", "embedded".
    var source: String
    /// Legacy NetEase numeric id; kept so existing cache files still decode.
    var netEaseID: Int?
    /// Provider-specific key (NetEase numeric id string, KuGou hash, LRCLIB id).
    var sourceID: String? = nil
    var manual: Bool
    var text: String
    var updatedAt: Date

    /// Parses the stored text back into a document, or nil for unknown sources
    /// and placeholder lyric text.
    func document() -> LyricDocument? {
        let lyricSource: LyricSource
        switch source {
        case "netEase":
            lyricSource = .netEase(id: netEaseID ?? Int(sourceID ?? "") ?? 0, title: title, artist: artist)
        case "kugou":
            lyricSource = .kugou(hash: sourceID ?? "", title: title, artist: artist)
        case "lrclib":
            lyricSource = .lrclib(id: Int(sourceID ?? "") ?? netEaseID ?? 0, title: title, artist: artist)
        case "demo":
            lyricSource = .demo
        case "sidecar":
            lyricSource = .sidecarLRC
        case "embedded":
            lyricSource = .embedded
        default:
            return nil
        }
        return LRC.parse(text, source: lyricSource)
    }
}

/// Lyrics cache with path-fingerprint keys: JSON records on disk, a small
/// in-memory LRU of parsed documents, and session-scoped negative/failure
/// markers so automatic lookups do not retry in a loop.
final class LyricsCache {
    private let directory: URL
    private let memoryLimit: Int
    private var memory: [String: LyricDocument] = [:]
    /// Keys in recency order: oldest first, most recently used last.
    private var memoryOrder: [String] = []
    private var notFound: Set<String> = []
    private var failedAt: [String: Date] = [:]

    init(directory: URL, memoryLimit: Int = 8) {
        self.directory = directory
        self.memoryLimit = memoryLimit
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// File tracks key on the normalized path; bundled demo tracks have no URL
    /// and key on their UUID.
    static func key(for track: Track) -> String {
        if let path = track.url?.standardizedFileURL.path {
            let digest = SHA256.hash(data: Data(path.utf8))
            return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        }
        return "demo-" + track.id.uuidString
    }

    /// Reads the disk record for `track`, ignoring it when the title/artist
    /// fingerprint no longer matches or its manual flag does not fit the caller.
    func record(for track: Track, manualOnly: Bool) -> LyricCacheRecord? {
        let key = LyricsCache.key(for: track)
        let file = directory.appendingPathComponent("\(key).json")
        guard let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(LyricCacheRecord.self, from: data),
              record.key == key,
              record.title == track.title,
              record.artist == track.artist,
              record.manual == manualOnly else {
            return nil
        }
        return record
    }

    func save(_ record: LyricCacheRecord) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return }
        let file = directory.appendingPathComponent("\(record.key).json")
        try? data.write(to: file, options: .atomic)
    }

    func memoryDocument(for track: Track) -> LyricDocument? {
        let key = LyricsCache.key(for: track)
        guard let document = memory[key] else { return nil }
        // Touch on hit so the LRU keeps recently viewed tracks.
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
        return document
    }

    func keep(_ document: LyricDocument, for track: Track) {
        let key = LyricsCache.key(for: track)
        memoryOrder.removeAll { $0 == key }
        memory[key] = document
        memoryOrder.append(key)
        while memoryOrder.count > memoryLimit {
            let evicted = memoryOrder.removeFirst()
            memory.removeValue(forKey: evicted)
        }
    }

    func markNotFound(for track: Track) {
        notFound.insert(LyricsCache.key(for: track))
    }

    func isNotFound(_ track: Track) -> Bool {
        notFound.contains(LyricsCache.key(for: track))
    }

    func markFailed(for track: Track, at now: Date = Date()) {
        failedAt[LyricsCache.key(for: track)] = now
    }

    /// True when a failure was recorded within `within` seconds before `now`.
    func recentFailure(for track: Track, now: Date = Date(), within: TimeInterval = 300) -> Bool {
        guard let failed = failedAt[LyricsCache.key(for: track)] else { return false }
        let elapsed = now.timeIntervalSince(failed)
        return elapsed >= 0 && elapsed < within
    }
}
