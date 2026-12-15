import Foundation

enum NetEaseError: Error, Equatable {
    case network
    case decoding
}

protocol LyricSearching: Sendable {
    func search(query: String, limit: Int) async throws -> [NetEaseCandidate]
    func fetchLyric(id: Int) async throws -> String?
    /// Provider-specific fetch hook; providers whose lyric lookup needs more
    /// than an integer id (for example KuGou's hash) override this.
    func fetchLyric(for candidate: NetEaseCandidate) async throws -> String?
}

extension LyricSearching {
    func fetchLyric(for candidate: NetEaseCandidate) async throws -> String? {
        try await fetchLyric(id: candidate.id)
    }
}

/// Minimal client for NetEase's public search and lyric endpoints. Only the
/// query text and song id leave the machine; no cookies, login or encryption.
struct NetEaseClient: LyricSearching, Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func search(query: String, limit: Int = 10) async throws -> [NetEaseCandidate] {
        let url = try Self.endpoint(path: "/api/search/get/web", items: [
            URLQueryItem(name: "csrf_token", value: ""),
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "offset", value: "0"),
            URLQueryItem(name: "total", value: "true"),
            URLQueryItem(name: "limit", value: String(limit))
        ])
        let data = try await get(url)
        do {
            return try Self.decodeSearch(data)
        } catch let error as NetEaseError {
            throw error
        } catch {
            throw NetEaseError.decoding
        }
    }

    func fetchLyric(id: Int) async throws -> String? {
        let url = try Self.endpoint(path: "/api/song/lyric", items: [
            URLQueryItem(name: "os", value: "pc"),
            URLQueryItem(name: "id", value: String(id)),
            URLQueryItem(name: "lv", value: "-1"),
            URLQueryItem(name: "kv", value: "-1"),
            URLQueryItem(name: "tv", value: "-1")
        ])
        let data = try await get(url)
        return try Self.decodeLyric(data)
    }

    // MARK: - Decoding

    static func decodeSearch(_ data: Data) throws -> [NetEaseCandidate] {
        let response: SearchResponse
        do {
            response = try JSONDecoder().decode(SearchResponse.self, from: data)
        } catch {
            throw NetEaseError.decoding
        }
        guard let songs = response.result?.songs else { return [] }
        return songs.map { song in
            NetEaseCandidate(
                id: song.id,
                title: song.name,
                artist: (song.artists ?? []).map(\.name).joined(separator: " / "),
                album: song.album?.name ?? "",
                duration: Double(song.duration ?? 0) / 1000
            )
        }
    }

    static func decodeLyric(_ data: Data) throws -> String? {
        let response: LyricResponse
        do {
            response = try JSONDecoder().decode(LyricResponse.self, from: data)
        } catch {
            throw NetEaseError.decoding
        }
        guard let text = response.lrc?.lyric else { return nil }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if LyricsPlaceholder.isPlaceholder(text) { return nil }
        return text
    }

    // MARK: - Transport

    private func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw NetEaseError.network
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NetEaseError.network
        }
        return data
    }

    private static func endpoint(path: String, items: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "music.163.com"
        components.path = path
        components.queryItems = items
        guard let url = components.url else { throw NetEaseError.network }
        return url
    }

    // MARK: - Wire formats

    private struct SearchResponse: Decodable {
        let result: SearchResult?
    }

    private struct SearchResult: Decodable {
        let songs: [Song]?
    }

    private struct Song: Decodable {
        let id: Int
        let name: String
        let artists: [Artist]?
        let album: Album?
        let duration: Int?
    }

    private struct Artist: Decodable {
        let name: String
    }

    private struct Album: Decodable {
        let name: String
    }

    private struct LyricResponse: Decodable {
        let lrc: LyricBlock?
    }

    private struct LyricBlock: Decodable {
        let lyric: String?
    }
}
