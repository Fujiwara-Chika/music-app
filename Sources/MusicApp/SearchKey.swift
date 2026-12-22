import Foundation

/// Precomputed search text for one track.
///
/// The library filter should find what a user of a CJK library actually types:
/// the tags as written, simplified Chinese, pinyin (full or initials), hiragana
/// and romaji. All representations are built once per track and stored on
/// `Track.searchKey`, so typing never runs ICU transliteration on the main
/// thread. A query is expanded the same way and matched as a plain substring.
///
/// Limits: Latin text is folded for case, width and diacritics (`Björk` →
/// `bjork`). Han text gains Hant→Hans and pinyin/initials. Kana text gains
/// katakana→hiragana and kana-only romaji. Japanese kanji readings are not
/// produced (that needs a dictionary); kanji-only text gets the Chinese
/// reading, which is useful when typing a Chinese transliteration but is not a
/// substitute for a Japanese reading table.
///
/// `Track.searchKey` is optional so snapshots written before the field existed
/// still decode; `LibraryStore.indexMissingSearchKeys` fills those in the
/// background, and the filter falls back to plain substring matching until then.
enum SearchKey {
    private static let hanToLatin = StringTransform(rawValue: "Han-Latin")
    private static let hantToHans = StringTransform(rawValue: "Hant-Hans")
    private static let katakanaToHiragana = StringTransform(rawValue: "Katakana-Hiragana")
    private static let hiraganaToLatin = StringTransform(rawValue: "Hiragana-Latin")

    /// One string holding every searchable representation of the metadata.
    static func build(title: String, artist: String, albumArtist: String,
                      album: String, genre: String) -> String {
        // Albums repeat their artist on every track; drop equal fields before
        // transliterating so the pass does not pay for them once per track.
        var seen: Set<String> = []
        let parts = [title, artist, albumArtist, album, genre].filter { part in
            let folded = fold(part)
            return !folded.isEmpty && seen.insert(folded).inserted
        }
        return variants(of: parts.joined(separator: " ")).joined(separator: " ")
    }

    /// The query-side expansion, mirroring `build`.
    static func queryVariants(_ input: String) -> [String] {
        variants(of: input)
    }

    /// Single Latin letters are left to the plain substring path: against the
    /// pinyin/initials keys they would match nearly every CJK track, which is
    /// noise rather than a filter.
    static func usesIndex(_ input: String) -> Bool {
        let folded = fold(input)
        guard !folded.isEmpty else { return false }
        let length = folded.count
        if containsHan(folded) || containsKana(folded) { return length >= 2 }
        return length >= 3
    }

    private static func variants(of raw: String) -> [String] {
        let original = fold(raw)
        guard !original.isEmpty else { return [] }
        var out: [String] = []
        func add(_ value: String) {
            let variant = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !variant.isEmpty && !out.contains(variant) { out.append(variant) }
        }
        add(original)

        let hasHan = containsHan(original)
        let hasKana = containsKana(original)
        if hasHan {
            let simplified = fold(original.applyingTransform(hantToHans, reverse: false) ?? original)
            add(simplified)
            // Mixed Japanese (kanji + kana) skips this: Han-Latin would give
            // the Chinese readings of the kanji, which are not a Japanese key.
            if !hasKana, let latin = simplified.applyingTransform(hanToLatin, reverse: false) {
                let folded = fold(latin)
                add(joined(folded))
                add(initials(of: folded))
            }
        }
        if hasKana {
            let hiragana = fold(original.applyingTransform(katakanaToHiragana, reverse: false) ?? original)
            add(hiragana)
            if let latin = hiragana.applyingTransform(hiraganaToLatin, reverse: false) {
                add(joined(fold(latin)))
            }
        }
        return out
    }

    private static func joined(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined()
    }

    private static func initials(of text: String) -> String {
        var out = ""
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            if let first = token.first, first.isLetter || first.isNumber { out.append(first) }
        }
        return out
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x309F).contains(scalar.value)
                || (0x30A0...0x30FF).contains(scalar.value)
                || (0x31F0...0x31FF).contains(scalar.value)
                || (0xFF66...0xFF9F).contains(scalar.value)
        }
    }

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
        }
    }
}

extension Track {
    /// Build the key for this track's current metadata.
    func makeSearchKey() -> String {
        SearchKey.build(title: title, artist: artist, albumArtist: albumArtist,
                        album: album, genre: genre)
    }
}
