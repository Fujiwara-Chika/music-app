import Foundation

enum KugouError: Error, Equatable {
    case network
    case decoding
}

/// Public KuGou search/lyric endpoints. KuGou has broad Japanese coverage and
/// returns time-synced LRC text; only the track metadata leaves the machine.
struct KugouClient: LyricSearching, Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func search(query: String, limit: Int = 10) async throws -> [NetEaseCandidate] {
        let url = try Self.url(host: "mobiles.kugou.com", path: "/api/v3/search/song", items: [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "keyword", value: query),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: String(limit)),
            URLQueryItem(name: "showtype", value: "1")
        ])
        let data = try await get(url, referer: "https://m.kugou.com/")
        return try Self.decodeSearch(data, limit: limit)
    }

    /// KuGou needs the search hash to look up lyrics, so `fetchLyric(for:)` is
    /// the real entry point; the id-only requirement is just a placeholder for
    /// the generic client protocol.
    func fetchLyric(id: Int) async throws -> String? {
        nil
    }

    func fetchLyric(for candidate: NetEaseCandidate) async throws -> String? {
        let keyword = NetEaseRanking.suggestedQuery(title: candidate.title, artist: candidate.artist)
        let durationMS = Int((max(candidate.duration, 0) * 1000).rounded())
        var items = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "duration", value: String(durationMS))
        ]
        if !candidate.providerID.isEmpty {
            items.append(URLQueryItem(name: "hash", value: candidate.providerID))
        }
        let searchURL = try Self.url(host: "krcs.kugou.com", path: "/search", items: items)
        let searchData = try await get(searchURL, referer: nil)
        let lyricCandidates = try Self.decodeLyricSearch(searchData)
        guard let chosen = Self.chooseLyricCandidate(lyricCandidates, for: candidate) else { return nil }

        let downloadURL = try Self.url(host: "lyrics.kugou.com", path: "/download", items: [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: chosen.id),
            URLQueryItem(name: "accesskey", value: chosen.accessKey),
            URLQueryItem(name: "fmt", value: "lrc"),
            URLQueryItem(name: "charset", value: "utf8")
        ])
        let data = try await get(downloadURL, referer: nil)
        return try Self.decodeLyric(data)
    }

    // MARK: - Decoding

    static func decodeSearch(_ data: Data, limit: Int = 10) throws -> [NetEaseCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KugouError.decoding
        }
        let info = (root["data"] as? [String: Any])?["info"] as? [[String: Any]] ?? []
        return info.prefix(limit).compactMap { item in
            guard let hash = item["hash"] as? String, !hash.isEmpty else { return nil }
            let songName = (item["songname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName = (item["filename"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (songName?.isEmpty == false ? songName : fileName) ?? ""
            guard !title.isEmpty else { return nil }
            let artist = (item["singername"] as? String) ?? ""
            let album = (item["album_name"] as? String) ?? ""
            let duration = Self.number(item["duration"])
            let numericID = Int(hash.prefix(8), radix: 16) ?? 0
            return NetEaseCandidate(id: numericID, title: title, artist: artist, album: album,
                                    duration: duration, provider: .kugou, providerID: hash)
        }
    }

    struct KugouLyricCandidate: Equatable, Sendable {
        let id: String
        let accessKey: String
        let song: String
        let singer: String
        let duration: TimeInterval
    }

    static func decodeLyricSearch(_ data: Data) throws -> [KugouLyricCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KugouError.decoding
        }
        let list = root["candidates"] as? [[String: Any]] ?? []
        return list.compactMap { item in
            let id = Self.string(item["id"])
            let accessKey = Self.string(item["accesskey"])
            guard !id.isEmpty, !accessKey.isEmpty else { return nil }
            let song = Self.string(item["song"])
            let singer = Self.string(item["singer"])
            // Candidate durations are milliseconds; the app uses seconds.
            let duration = Self.number(item["duration"]) / 1000
            return KugouLyricCandidate(id: id, accessKey: accessKey, song: song,
                                       singer: singer, duration: duration)
        }
    }

    static func decodeLyric(_ data: Data) throws -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KugouError.decoding
        }
        if let status = root["status"] as? NSNumber, status.intValue != 200 {
            return nil
        }
        guard let content = root["content"] as? String, !content.isEmpty,
              let decoded = Data(base64Encoded: content, options: [.ignoreUnknownCharacters]),
              let text = LRC.decodeText(decoded) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !LyricsPlaceholder.isPlaceholder(text) else { return nil }
        return text
    }

    private static func chooseLyricCandidate(_ candidates: [KugouLyricCandidate],
                                              for track: NetEaseCandidate) -> KugouLyricCandidate? {
        guard !candidates.isEmpty else { return nil }
        let mapped = candidates.enumerated().map { index, item in
            NetEaseCandidate(id: index, title: item.song, artist: item.singer, album: "",
                             duration: item.duration, provider: .kugou, providerID: String(index))
        }
        let ranked = NetEaseRanking.rank(mapped, title: track.title, artist: track.artist,
                                         album: track.album, duration: track.duration)
        if let best = ranked.first(where: {
            NetEaseRanking.isConfident($0, title: track.title, artist: track.artist,
                                       album: track.album, duration: track.duration)
        }), candidates.indices.contains(best.id) {
            return candidates[best.id]
        }
        return candidates.first
    }

    // MARK: - Transport

    private func get(_ url: URL, referer: String?) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw KugouError.network
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw KugouError.network
        }
        return data
    }

    private static func url(host: String, path: String, items: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = items
        guard let url = components.url else { throw KugouError.network }
        return url
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let number = value as? NSNumber { return number.stringValue }
        return ""
    }

    private static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) ?? 0 }
        return 0
    }
}
