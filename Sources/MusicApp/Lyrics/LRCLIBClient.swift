import Foundation

enum LRCLIBError: Error, Equatable {
    case network
    case decoding
}

/// LRCLIB is an open, key-free lyrics database with community-synced LRC.
/// Search results carry metadata; the lyric text is fetched by record id.
struct LRCLIBClient: LyricSearching, Sendable {
    private let session: URLSession
    static let userAgent = "Nocturne/2.39 (https://github.com/Fujiwara-Chika/music-app)"

    init(session: URLSession = .shared) { self.session = session }

    func search(query: String, limit: Int = 10) async throws -> [NetEaseCandidate] {
        let url = try Self.url(path: "/api/search", items: [URLQueryItem(name: "q", value: query)])
        let data = try await get(url)
        return try Self.decodeSearch(data, limit: limit)
    }

    func fetchLyric(id: Int) async throws -> String? {
        let url = try Self.url(path: "/api/get/\(id)", items: [])
        let data = try await get(url)
        return try Self.decodeLyric(data)
    }

    func fetchLyric(for candidate: NetEaseCandidate) async throws -> String? {
        let id = Int(candidate.providerID) ?? candidate.id
        return try await fetchLyric(id: id)
    }

    // MARK: - Decoding

    private struct SearchItem: Decodable {
        let id: Int
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
    }

    static func decodeSearch(_ data: Data, limit: Int = 10) throws -> [NetEaseCandidate] {
        let items: [SearchItem]
        do {
            items = try JSONDecoder().decode([SearchItem].self, from: data)
        } catch {
            throw LRCLIBError.decoding
        }
        return items.prefix(limit).compactMap { item in
            guard let title = item.trackName, !title.isEmpty, item.instrumental != true else { return nil }
            return NetEaseCandidate(
                id: item.id,
                title: title,
                artist: item.artistName ?? "",
                album: item.albumName ?? "",
                duration: item.duration ?? 0,
                provider: .lrclib,
                providerID: String(item.id)
            )
        }
    }

    private struct LyricItem: Decodable {
        let instrumental: Bool?
        let syncedLyrics: String?
        let plainLyrics: String?
    }

    static func decodeLyric(_ data: Data) throws -> String? {
        let item: LyricItem
        do {
            item = try JSONDecoder().decode(LyricItem.self, from: data)
        } catch {
            throw LRCLIBError.decoding
        }
        guard item.instrumental != true else { return nil }
        for text in [item.syncedLyrics, item.plainLyrics] {
            guard let text else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !LyricsPlaceholder.isPlaceholder(text) { return text }
        }
        return nil
    }

    // MARK: - Transport

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LRCLIBError.network
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LRCLIBError.network
        }
        return data
    }

    private static func url(path: String, items: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        if !items.isEmpty { components.queryItems = items }
        guard let url = components.url else { throw LRCLIBError.network }
        return url
    }
}
