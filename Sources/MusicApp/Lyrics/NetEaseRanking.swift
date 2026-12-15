import Foundation

struct NetEaseCandidate: Hashable, Sendable {
    let id: Int
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    var provider: LyricProvider = .netEase
    var providerID: String = ""

    /// Stable identity across providers; NetEase historically exposes only the
    /// numeric id while KuGou/LRCLIB carry their own string key.
    var cacheKey: String {
        "\(provider.rawValue):\(providerID.isEmpty ? String(id) : providerID)"
    }
}

/// Pure matching/scoring used both to order search hits and to decide whether
/// an automatic lookup is trustworthy enough to display.
///
/// Metadata is matched in the user's priority order: artist > album > title.
/// Singles are often also included on an album, so the album is compared with
/// release suffixes such as " - Single" removed and is never a hard requirement
/// when artist and title already agree. Instrumental tracks never match lyrics.
enum NetEaseRanking {
    static func rank(_ candidates: [NetEaseCandidate], title: String, artist: String, album: String = "", duration: TimeInterval) -> [NetEaseCandidate] {
        let usable = candidates.filter { !isInstrumental($0.title) }
        let scored = usable.enumerated().map { index, candidate -> (candidate: NetEaseCandidate, score: Int, index: Int) in
            (candidate, score(candidate, title: title, artist: artist, album: album, duration: duration), index)
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }.map(\.candidate)
    }

    static func isConfident(_ candidate: NetEaseCandidate, title: String, artist: String, album: String = "", duration: TimeInterval) -> Bool {
        guard !isInstrumental(title), !isInstrumental(candidate.title) else { return false }
        let titleOK = titleMatch(candidate.title, title)
        let albumOK = albumMatch(candidate.album, album)
        if folded(artist).isEmpty {
            return titleOK && (albumOK || durationMatch(candidate.duration, duration))
        }
        // Artist is the primary key and title must agree too: a cover or
        // karaoke result from another artist must never pass. Album only
        // influences ranking, because a single is often also on an album.
        return artistMatch(candidate.artist, artist) && titleOK
    }

    /// True when a title marks an instrumental/off-vocal track, which should not
    /// be matched to lyrics even if a vocal version has the same base title.
    static func isInstrumental(_ title: String) -> Bool {
        folded(title).contains("instrumental")
    }

    /// Suggested manual/automatic query: title plus the primary artist, dropping
    /// featured-artist styling that otherwise makes NetEase return karaoke
    /// covers or unrelated versions.
    static func suggestedQuery(title: String, artist: String) -> String {
        [title, primaryArtist(artist)]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Ordered fallback queries for automatic lookup. The first query uses the
    /// primary artist; if no confident result exists, try the album and finally
    /// the bare title (which helps with script/metadata differences).
    static func searchQueries(title: String, artist: String, album: String) -> [String] {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var queries: [String] = []
        func add(_ parts: [String]) {
            let query = parts
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !query.isEmpty else { return }
            let key = folded(query)
            if !queries.contains(where: { key == folded($0) }) { queries.append(query) }
        }
        add([cleanTitle, primaryArtist(artist)])
        add([cleanTitle, albumBase(album)])
        add([cleanTitle])
        return queries
    }

    // MARK: - Scoring

    private static func score(_ candidate: NetEaseCandidate, title: String, artist: String, album: String, duration: TimeInterval) -> Int {
        var total = 0
        let queryTokens = artistTokens(artist)
        let candidateTokens = artistTokens(candidate.artist)
        if tokensCrossMatch(candidateTokens, queryTokens) {
            // Artist outranks any possible album + title + duration combination.
            total += 120
            if primaryArtistMatches(candidate.artist, artist) { total += 20 }
            if !queryTokens.isEmpty && queryTokens.allSatisfy({ q in
                candidateTokens.contains { tokenMatch(q, $0) }
            }) {
                total += 10
            }
        }
        if albumMatch(candidate.album, album) { total += 60 }
        let queryTitle = folded(title)
        let candidateTitle = folded(candidate.title)
        if !queryTitle.isEmpty && queryTitle == candidateTitle {
            total += 40
        } else if titleMatch(candidate.title, title) {
            total += 25
        }
        if candidate.duration > 0 && duration > 0 {
            let delta = abs(candidate.duration - duration)
            if delta <= 2 {
                total += 8
            } else if delta <= 10 {
                total += 4
            }
        }
        return total
    }

    // MARK: - Matching

    private static func titleMatch(_ candidateTitle: String, _ queryTitle: String) -> Bool {
        let a = folded(candidateTitle)
        let b = folded(queryTitle)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || a.contains(b) || b.contains(a)
    }

    private static func albumMatch(_ candidateAlbum: String, _ queryAlbum: String) -> Bool {
        let a = folded(albumBase(candidateAlbum))
        let b = folded(albumBase(queryAlbum))
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let shorter = min(a.count, b.count)
        return shorter >= 4 && (a.contains(b) || b.contains(a))
    }

    private static func artistMatch(_ candidateArtist: String, _ queryArtist: String) -> Bool {
        let candidateTokens = artistTokens(candidateArtist)
        let queryTokens = artistTokens(queryArtist)
        guard !candidateTokens.isEmpty, !queryTokens.isEmpty else { return false }
        return tokensCrossMatch(candidateTokens, queryTokens)
    }

    private static func tokensCrossMatch(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        for left in lhs {
            for right in rhs where tokenMatch(left, right) { return true }
        }
        return false
    }

    private static func tokenMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        // Short names ("A", "AI") must not match as substrings of unrelated
        // artists; longer localized names tolerate suffix differences.
        guard min(lhs.count, rhs.count) >= 3 else { return false }
        return lhs.contains(rhs) || rhs.contains(lhs)
    }

    private static func primaryArtistMatches(_ candidateArtist: String, _ queryArtist: String) -> Bool {
        guard let candidatePrimary = artistTokens(candidateArtist).first,
              let queryPrimary = artistTokens(queryArtist).first else { return false }
        return tokenMatch(candidatePrimary, queryPrimary)
    }

    /// Splits collaborations and featured-artist credits:
    /// `"HoneyWorks feat.ちゅーたん(CV.早見沙織)"` → `["HoneyWorks", "ちゅーたん", "早見沙織"]`.
    private static func artistComponents(_ raw: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: artistSeparatorPattern, with: "/", options: .regularExpression)
        return normalized
            .split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func artistTokens(_ raw: String) -> [String] {
        artistComponents(raw).map(folded).filter { !$0.isEmpty }
    }

    private static func primaryArtist(_ raw: String) -> String {
        artistComponents(raw).first ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func durationMatch(_ candidateDuration: TimeInterval, _ queryDuration: TimeInterval) -> Bool {
        guard candidateDuration > 0, queryDuration > 0 else { return false }
        return abs(candidateDuration - queryDuration) <= 10
    }

    private static let artistSeparatorPattern =
        #"(?i)\s*(?:/|,|&|、|×|・|•|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b|\bcv[.:：]?|\bvo[.:：]?|[()（）\[\]])\s*"#

    private static let releaseSuffixes = [
        " - single", " (single)", " [single]", " -single", "(single)", "[single]",
        " - ep", " (ep)", " [ep]", " -ep", "(ep)", "[ep]"
    ]

    /// Drops release-type suffixes while keeping the original text for search.
    private static func albumBase(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            let lowered = text.lowercased()
            guard let suffix = releaseSuffixes.first(where: { lowered.hasSuffix($0) }) else { break }
            text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Folds width, case, diacritics and traditional/simplified Chinese and
    /// drops whitespace/punctuation so localized metadata compares reliably.
    private static func folded(_ text: String) -> String {
        var lowered = text.lowercased()
        if let simplified = lowered.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) {
            lowered = simplified
        }
        let folded = lowered
            .folding(options: [.widthInsensitive, .diacriticInsensitive], locale: nil)
        return String(folded.filter { $0.isLetter || $0.isNumber })
    }
}
