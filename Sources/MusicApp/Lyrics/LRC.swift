import Foundation
import CoreFoundation

enum LRC {
    /// Parses LRC text or plain lyrics into a document. Returns nil for empty
    /// input, placeholder text, or timed input with no lyric text at all.
    static func parse(_ text: String, source: LyricSource) -> LyricDocument? {
        guard !LyricsPlaceholder.isPlaceholder(text) else { return nil }

        let normalized = normalizingTimeTags(text)
        let rawLines = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var offset = 0
        var sawTimeTag = false
        var timed: [(lineIndex: Int, sequence: Int, line: LyricLine)] = []
        var untimed: [String] = []
        var sequence = 0

        for (lineIndex, raw) in rawLines.enumerated() {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // ID tags like [ti:...] / [ar:...] / [offset:...] are metadata, never lyric lines.
            if let idMatch = firstMatch(idTagRegex, in: line),
               let keyRange = Range(idMatch.range(at: 1), in: line),
               let valueRange = Range(idMatch.range(at: 2), in: line) {
                let key = String(line[keyRange]).lowercased()
                if key == "offset" {
                    let value = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
                    offset = Int(value) ?? 0
                }
                continue
            }

            guard let timedMatch = firstMatch(timedLineRegex, in: line) else {
                untimed.append(line)
                continue
            }
            sawTimeTag = true

            guard let tagsRange = Range(timedMatch.range(at: 1), in: line),
                  let bodyRange = Range(timedMatch.range(at: 2), in: line) else { continue }
            let tagsText = String(line[tagsRange])
            var body = String(line[bodyRange])
            // Strip inline translation/romanization attachments and inline timestamps.
            body = body.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)
            body = body.replacingOccurrences(of: #"<[0-9:,]+>"#, with: "", options: .regularExpression)
            let cleaned = body.trimmingCharacters(in: .whitespaces)

            for tag in allMatches(timeTagRegex, in: tagsText) {
                guard let minutesRange = Range(tag.range(at: 1), in: tagsText),
                      let secondsRange = Range(tag.range(at: 2), in: tagsText) else { continue }
                var rawTime = (Double(tagsText[minutesRange]) ?? 0) * 60
                    + (Double(tagsText[secondsRange]) ?? 0)
                if tag.range(at: 3).location != NSNotFound,
                   let fractionRange = Range(tag.range(at: 3), in: tagsText) {
                    rawTime += Double("0." + tagsText[fractionRange]) ?? 0
                }
                let time = rawTime - Double(offset) / 1000
                timed.append((lineIndex, sequence, LyricLine(time: time, text: cleaned)))
                sequence += 1
            }
        }

        if !sawTimeTag {
            guard !untimed.isEmpty else { return nil }
            return LyricDocument(lines: untimed.map { LyricLine(time: 0, text: $0) },
                                 hasTimeline: false, source: source)
        }

        // Stable ascending sort: ties keep their original file order.
        let sorted = timed.sorted {
            if $0.line.time != $1.line.time { return $0.line.time < $1.line.time }
            if $0.lineIndex != $1.lineIndex { return $0.lineIndex < $1.lineIndex }
            return $0.sequence < $1.sequence
        }
        let lines = sorted.map(\.line)
        guard lines.contains(where: { !$0.text.isEmpty }) else { return nil }
        return LyricDocument(lines: lines, hasTimeline: true, source: source)
    }

    /// Decodes lyric bytes: UTF-8, UTF-16 only when signalled by a BOM or a
    /// clear zero-byte pattern, GB18030 otherwise, with a final UTF-16 fallback.
    static func decodeText(_ data: Data) -> String? {
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let utf16Encoding = utf16EncodingHint(for: data)
        if let text = String(data: data, encoding: .utf8),
           !(utf16Encoding != nil && text.contains("\u{0}")) {
            return strippingBOM(text)
        }
        if let encoding = utf16Encoding,
           let text = String(data: data, encoding: encoding) {
            return strippingBOM(text)
        }
        if let text = String(data: data, encoding: gb18030) {
            return strippingBOM(text)
        }
        if let text = String(data: data, encoding: .utf16) {
            return strippingBOM(text)
        }
        return nil
    }

    private static func strippingBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// Returns a UTF-16 encoding only when the bytes carry a UTF-16 BOM or an
    /// alternating zero-byte pattern typical of UTF-16 ASCII/Latin text.
    private static func utf16EncodingHint(for data: Data) -> String.Encoding? {
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        if bytes[0] == 0xFF && bytes[1] == 0xFE { return .utf16 }
        if bytes[0] == 0xFE && bytes[1] == 0xFF { return .utf16 }
        guard bytes.count >= 4, bytes.count % 2 == 0 else { return nil }
        var evenZeros = 0
        var oddZeros = 0
        let pairs = bytes.count / 2
        for index in 0..<pairs {
            if bytes[index * 2] == 0 { evenZeros += 1 }
            if bytes[index * 2 + 1] == 0 { oddZeros += 1 }
        }
        let threshold = max(2, pairs / 5)
        if oddZeros >= threshold && evenZeros * 3 <= oddZeros {
            return .utf16LittleEndian
        }
        if evenZeros >= threshold && oddZeros * 3 <= evenZeros {
            return .utf16BigEndian
        }
        return nil
    }

    /// `[00:21:99]` (NetEase's malformed colon-milliseconds) -> `[00:21.99]`.
    static func normalizingTimeTags(_ text: String) -> String {
        text.replacingOccurrences(of: #"(\[\d+:\d+):(\d+\])"#,
                                  with: "$1.$2", options: .regularExpression)
    }

    private static let idTagRegex = #"^\[([A-Za-z]+):(.+)\]$"#
    private static let timedLineRegex = #"^((?:\[\d+:\d+(?:\.\d+)?\])+)(.*)$"#
    private static let timeTagRegex = #"\[(\d+):(\d+)(?:\.(\d+))?\]"#

    private static func firstMatch(_ pattern: String, in text: String) -> NSTextCheckingResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range)
    }

    private static func allMatches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range)
    }
}
