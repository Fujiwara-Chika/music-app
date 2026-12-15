import SwiftUI

/// Manual lyrics search: prefilled query, ranked candidates from every online
/// source, click to fetch and apply. Presented as a sheet from the 歌词 menu.
struct LyricsSearchSheet: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var lyrics: LyricsController
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var store: LibraryStore
    @State private var query: String = ""
    @State private var hasSearched = false
    @FocusState private var queryFocused: Bool

    /// The track the search applies to: whatever the lyrics controller is
    /// tracking, else the playing or selected track. Search is disabled when
    /// there is no track at all.
    private var track: Track? { lyrics.activeTrack ?? player.currentTrack ?? store.selectedTrack }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("搜索歌词")
                .font(Typo.panelTitle)
                .foregroundStyle(Theme.text)

            if let track {
                Text("\(track.title) — \(track.artist)")
                    .font(Typo.panelMeta)
                    .foregroundStyle(Theme.textSecondary)
            }

            searchRow
            status
            candidatesList

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("关闭") { lyrics.isSearchSheetPresented = false }
            }
        }
        .padding(16)
        .frame(width: 460, height: 420)
        .background(palette.panelBG)
        .task {
            // Prefill from the current track and run the search once, so opening
            // the sheet already shows ranked candidates.
            guard let track else { return }
            query = NetEaseRanking.suggestedQuery(title: track.title, artist: track.artist)
            hasSearched = true
            queryFocused = true
            await lyrics.search(query: query)
        }
    }

    // MARK: - Search field

    private var searchRow: some View {
        HStack(spacing: 8) {
            TextField("歌名 艺术家", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($queryFocused)
                .disabled(track == nil)
                .onSubmit { runSearch() }
            Button("搜索") { runSearch() }
                .disabled(track == nil || trimmedQuery.isEmpty)
        }
    }

    private func runSearch() {
        let q = trimmedQuery
        guard !q.isEmpty, track != nil else { return }
        hasSearched = true
        Task { await lyrics.search(query: q) }
    }

    // MARK: - Progress / error / empty states

    @ViewBuilder
    private var status: some View {
        if lyrics.isSearching {
            ProgressView()
                .controlSize(.small)
        } else if let error = lyrics.searchError {
            Text(error)
                .font(Typo.lyrics)
                .foregroundStyle(Theme.textSecondary)
        } else if hasSearched && lyrics.candidates.isEmpty {
            Text("没有找到匹配的歌词")
                .font(Typo.lyrics)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    // MARK: - Candidate list

    private var candidatesList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(lyrics.candidates, id: \.self) { candidate in
                    Button {
                        Task { await lyrics.choose(candidate) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.title)
                                .font(Typo.panelMeta)
                                .foregroundStyle(Theme.text)
                            Text(Self.metaText(candidate))
                                .font(Typo.lyrics)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// Metadata line shows where each result comes from so the user can pick a
    /// source when the automatic match used a different provider.
    private static func metaText(_ candidate: NetEaseCandidate) -> String {
        [candidate.artist, candidate.album, durationText(candidate.duration), candidate.provider.displayName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// "m:ss" — the manual sheet shows duration as a secondary hint, not as a
    /// seekable time, so a plain monospaced string is enough.
    private static func durationText(_ duration: TimeInterval) -> String {
        let d = Int(duration)
        return String(format: "%d:%02d", d / 60, d % 60)
    }
}
