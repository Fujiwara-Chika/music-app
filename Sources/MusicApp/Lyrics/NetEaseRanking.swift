import Foundation

struct NetEaseCandidate: Hashable, Sendable {
    let id: Int
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
}

/// Pure matching/scoring used both to order search hits and to decide whether
/// an automatic lookup is trustworthy enough to display.
enum NetEaseRanking {
    static func rank(_ candidates: [NetEaseCandidate], title: String, artist: String, duration: TimeInterval) -> [NetEaseCandidate] {
        let scored = candidates.enumerated().map { index, candidate -> (candidate: NetEaseCandidate, score: Int, index: Int) in
            (candidate, score(candidate, title: title, artist: artist, duration: duration), index)
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }.map(\.candidate)
    }

    static func isConfident(_ candidate: NetEaseCandidate, title: String, artist: String, duration: TimeInterval) -> Bool {
        titleMatch(candidate.title, title) && (artistMatch(candidate.artist, artist) || durationMatch(candidate.duration, duration))
    }

    // MARK: - Scoring

    private static func score(_ candidate: NetEaseCandidate, title: String, artist: String, duration: TimeInterval) -> Int {
        var total = 0
        let queryTitle = folded(title)
        let candidateTitle = folded(candidate.title)
        if !queryTitle.isEmpty && !candidateTitle.isEmpty {
            if queryTitle == candidateTitle {
                total += 30
            } else if queryTitle.contains(candidateTitle) || candidateTitle.contains(queryTitle) {
                total += 20
            }
        }
        if artistMatch(candidate.artist, artist) { total += 15 }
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

    private static func artistMatch(_ candidateArtist: String, _ queryArtist: String) -> Bool {
        let candidateParts = artistParts(candidateArtist)
        let queryParts = artistParts(queryArtist)
        guard !candidateParts.isEmpty, !queryParts.isEmpty else { return false }
        for c in candidateParts {
            for q in queryParts {
                if c == q || c.contains(q) || q.contains(c) { return true }
            }
        }
        return false
    }

    private static func artistParts(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "/" || $0 == "," || $0 == "&" })
            .map { folded(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func durationMatch(_ candidateDuration: TimeInterval, _ queryDuration: TimeInterval) -> Bool {
        guard candidateDuration > 0, queryDuration > 0 else { return false }
        return abs(candidateDuration - queryDuration) <= 10
    }

    /// Folds width, case and diacritics and drops all whitespace (including the
    /// full-width space) so Japanese/English metadata compares reliably.
    private static func folded(_ text: String) -> String {
        let lowered = text
            .lowercased()
            .folding(options: [.widthInsensitive, .diacriticInsensitive], locale: nil)
        return String(lowered.filter { !$0.isWhitespace })
    }
}
