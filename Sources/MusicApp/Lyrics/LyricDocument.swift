import Foundation

struct LyricLine: Hashable {
    let time: TimeInterval
    let text: String
}

enum LyricSource: Hashable {
    case demo
    case sidecarLRC
    case embedded
    case netEase(id: Int, title: String, artist: String)
    case kugou(hash: String, title: String, artist: String)
    case lrclib(id: Int, title: String, artist: String)
}

struct LyricDocument: Hashable {
    var lines: [LyricLine]
    var hasTimeline: Bool
    var source: LyricSource

    /// Index of the last line whose time <= `time`. Nil before the first line
    /// or for untimed documents. Binary search, so a 1000-line lyric costs ~10
    /// comparisons on a 15 Hz clock.
    func lineIndex(at time: TimeInterval) -> Int? {
        guard hasTimeline, !lines.isEmpty else { return nil }
        var low = 0, high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }
}

enum LyricsPlaceholder {
    /// True for NetEase's "no lyric" / instrumental placeholders and for text
    /// with no content left after tags are stripped.
    static func isPlaceholder(_ text: String) -> Bool {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { line -> String in
                let stripped = line.replacingOccurrences(of: tagRegex, with: "", options: .regularExpression)
                return stripped.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
        if lines.isEmpty { return true }
        if lines.contains(where: { $0.contains("暂无歌词") }) { return true }
        if lines.count <= 2 && lines.joined().contains("纯音乐") { return true }
        return false
    }

    /// Matches any bracketed tag, including timestamp and ID tags.
    private static let tagRegex = #"\[[^\]]*\]"#
}
