import Foundation
import AVFoundation

/// Resolves lyrics that ship with the music itself: demo data on the track,
/// a sibling `.lrc` file, or an embedded USLT / ©lyr tag. Online lookup is the
/// controller's job; everything here is local and offline.
enum LyricsResolver {
    /// Lyrics bundled with the demo library (`Track.lyrics`), timed or plain.
    static func demoDocument(for track: Track) -> LyricDocument? {
        guard !track.lyrics.isEmpty else { return nil }
        let text = track.lyrics.joined(separator: "\n")
        if let doc = LRC.parse(text, source: .demo) { return doc }
        return LyricDocument(lines: track.lyrics.map { LyricLine(time: 0, text: $0) },
                             hasTimeline: false, source: .demo)
    }

    /// First available local source: demo → sidecar `.lrc` → embedded tag.
    static func resolveLocal(for track: Track) async -> LyricDocument? {
        if let demo = demoDocument(for: track) { return demo }
        guard let url = track.url else { return nil }
        if let sidecar = readSidecar(for: url) { return sidecar }
        return await readEmbedded(for: url)
    }

    /// Sibling `.lrc` next to the audio file: same directory, same basename,
    /// extension matched case-insensitively.
    static func sidecarURL(for audioURL: URL) -> URL? {
        let dir = audioURL.deletingLastPathComponent()
        let base = audioURL.deletingPathExtension()
        let direct = [base.appendingPathExtension("lrc"), base.appendingPathExtension("LRC")]
        for candidate in direct where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        // A file named `Song.LRC` or `song.Lrc` is not found by the exact paths
        // above, so scan the directory for a case-insensitive basename match.
        let basename = base.lastPathComponent
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return nil
        }
        for entry in entries {
            let candidate = URL(fileURLWithPath: entry)
            guard candidate.pathExtension.lowercased() == "lrc",
                  candidate.deletingPathExtension().lastPathComponent
                    .caseInsensitiveCompare(basename) == .orderedSame else { continue }
            return dir.appendingPathComponent(entry)
        }
        return nil
    }

    /// Reads and parses a sibling `.lrc` file, or nil when absent/unreadable.
    static func readSidecar(for audioURL: URL) -> LyricDocument? {
        guard let url = sidecarURL(for: audioURL),
              let data = try? Data(contentsOf: url),
              let text = LRC.decodeText(data) else { return nil }
        return LRC.parse(text, source: .sidecarLRC)
    }

    /// Reads an embedded lyric tag (ID3 USLT or iTunes ©lyr) via AVFoundation.
    static func readEmbedded(for url: URL) async -> LyricDocument? {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.metadata) else { return nil }
        for item in items {
            let raw = item.identifier?.rawValue.lowercased() ?? ""
            let isLyricTag = item.identifier == .id3MetadataUnsynchronizedLyric
                || item.identifier == .iTunesMetadataLyrics
                || raw.contains("uslt") || raw.contains("©lyr") || raw.contains("%a9lyr")
            guard isLyricTag else { continue }
            if let text = try? await item.load(.stringValue),
               let doc = LRC.parse(text, source: .embedded) {
                return doc
            }
        }
        return nil
    }
}
