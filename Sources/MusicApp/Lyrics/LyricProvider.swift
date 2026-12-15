import Foundation

/// Online lyric sources. Japanese titles/artists contain kana and are usually
/// covered best by KuGou, while the other catalogs are stronger elsewhere.
enum LyricProvider: String, Codable, CaseIterable, Sendable {
    case netEase
    case kugou
    case lrclib

    var displayName: String {
        switch self {
        case .netEase:
            return "网易云"
        case .kugou:
            return "酷狗"
        case .lrclib:
            return "LRCLIB"
        }
    }

    /// Automatic lookup starts with KuGou for Japanese metadata and with
    /// NetEase otherwise; every provider is still tried in turn.
    static func autoOrder(title: String, artist: String) -> [LyricProvider] {
        if containsKana(title + " " + artist) {
            return [.kugou, .netEase, .lrclib]
        }
        return [.netEase, .kugou, .lrclib]
    }

    static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF:
                return true
            default:
                return false
            }
        }
    }
}

struct LyricProviderClient: Sendable {
    let provider: LyricProvider
    let client: any LyricSearching
}
