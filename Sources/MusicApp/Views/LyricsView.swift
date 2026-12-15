import SwiftUI

/// The lyrics block above the spectrum: metadata lines, then either synced
/// scrolling lines (current line highlighted, click to seek) or static lines.
struct LyricsView: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var lyrics: LyricsController
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var appearance: AppearanceSettings
    let track: Track?

    private var lyricist: String { track?.lyricist ?? "" }
    private var composer: String { track?.composer ?? "" }
    private var lyricsFontSize: CGFloat { CGFloat(appearance.lyricsFontSize) }

    var body: some View {
        VStack(spacing: 8) {
            if !lyricist.isEmpty {
                Text("作词：\(lyricist)")
                    .font(Typo.face(lyricsFontSize))
                    .foregroundStyle(Theme.textSecondary)
            }

            if !composer.isEmpty {
                Text("作曲：\(composer)")
                    .font(Typo.face(lyricsFontSize))
                    .foregroundStyle(palette.accent)
            }

            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let doc = lyrics.document, doc.hasTimeline, !doc.lines.isEmpty {
            SyncedLyricsBody(document: doc, fontSize: lyricsFontSize) { player.seek(to: $0) }
                .mask(LyricsFadeMask())
        } else if let doc = lyrics.document, !doc.lines.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                Text(doc.lines.map(\.text).joined(separator: "\n"))
                    .font(Typo.face(lyricsFontSize))
                    .foregroundStyle(Theme.textSecondary)
                    .lineSpacing(8)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 8)
            .mask(LyricsFadeMask())
        } else {
            switch lyrics.status {
            case .loading:
                statusText("正在获取歌词…")
            case .empty, .failed:
                statusText("暂无歌词")
            case .idle, .loaded:
                EmptyView()
            }
        }
    }

    private func statusText(_ text: String) -> some View {
        Text(text)
            .font(Typo.face(lyricsFontSize))
            .foregroundStyle(Theme.textDim)
            .frame(maxWidth: .infinity)
    }
}

/// Soft top/bottom edge fade for the lyrics lines, so lines scrolling toward the
/// edges dissolve instead of hard-clipping against the metadata and spectrum.
private struct LyricsFadeMask: View {
    var body: some View {
        GeometryReader { geometry in
            let height = max(geometry.size.height, 1)
            let fade = min(34, max(18, height * 0.16))
            let edge = min(0.45, fade / height)
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: edge),
                    .init(color: .black, location: 1 - edge),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

/// The timed lyrics list. It subscribes to `ProgressClock` on its own — never the
/// panel — and only assigns `currentIndex` when the line actually changes, so a
/// 15 Hz clock does not redraw the rest of the window.
private struct SyncedLyricsBody: View {
    let document: LyricDocument
    let fontSize: CGFloat
    let onSeek: (TimeInterval) -> Void
    @EnvironmentObject private var clock: ProgressClock
    @State private var currentIndex: Int?

    var body: some View {
        if RenderMode.isOffscreen {
            offscreen
        } else {
            scrolled
        }
    }

    /// `ImageRenderer` cannot lay out a `ScrollView`/`LazyVStack`, so the render
    /// path draws every line eagerly and highlights by the static playhead.
    private var offscreen: some View {
        VStack(spacing: 8) {
            ForEach(Array(document.lines.enumerated()), id: \.offset) { offset, line in
                lineText(line.text, current: offset == document.lineIndex(at: clock.progress))
            }
        }
    }

    private var scrolled: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(Array(document.lines.enumerated()), id: \.offset) { offset, line in
                        Button {
                            onSeek(line.time)
                        } label: {
                            lineText(line.text, current: offset == currentIndex)
                        }
                        .buttonStyle(.plain)
                        .id(offset)
                    }
                }
                .padding(.vertical, 90)
            }
            .onReceive(clock.$progress) { time in update(time) }
            .onAppear { update(clock.progress) }
            .onChange(of: currentIndex) { _, idx in
                guard let idx else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(idx, anchor: .center)
                }
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func lineText(_ text: String, current: Bool) -> some View {
        Text(text.isEmpty ? " " : text)
            .font(current ? Typo.face(fontSize + 1, .semibold) : Typo.face(fontSize))
            .foregroundStyle(current ? Theme.textStrong : Theme.textSecondary.opacity(0.7))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private func update(_ time: TimeInterval) {
        let idx = document.lineIndex(at: time)
        guard idx != currentIndex else { return }
        currentIndex = idx
    }
}
