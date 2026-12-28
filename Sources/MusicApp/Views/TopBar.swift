import SwiftUI

/// Window chrome following the foobox reference's flat 48pt icon-tab strip and
/// blue active underline, with macOS's real traffic lights instead of hand-drawn
/// Windows window buttons.
///
/// The original skin is the look the user wants to keep: a flat row of view
/// icons, a recessed "library" strip that doubles as the drag handle, and thin
/// line glyphs. Only the window controls are native macOS: AppKit draws the real
/// traffic lights at the top left, and the ⋯ popover is macOS-native.
///
/// The buttons take no keyboard focus, so ⌘-less space keeps toggling playback
/// even after the toolbar has been used.
struct TopBar: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var appearance: AppearanceSettings
    @State private var showsOptions = false
    @EnvironmentObject private var player: PlayerEngine

    @State private var hoveredKey: String?

    private enum L {
        /// Room for the traffic lights, which AppKit draws at the top left.
        static let trafficLightInset: CGFloat = 78
        static let tabWidth: CGFloat = 46
        static let underlineHeight: CGFloat = 2
        static let controlSize: CGFloat = 28
        static let symbolSize: CGFloat = 15
        static let trailingPadding: CGFloat = 14
    }

    private static let modes: [(ViewMode, String, String)] = [
        (.playlist, "list.bullet", "播放列表"),
        (.artists, "person", "艺术家"),
        (.albums, "square.stack", "专辑"),
        (.genres, "music.note.list", "流派"),
        (.mood, "waveform.path.ecg", "心情"),
        (.stats, "chart.bar", "播放统计"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: L.trafficLightInset)

            modePicker

            // Reference puts a short recessed "library" band next to the tabs,
            // then leaves the rest of the bar flat for dragging.
            HStack(spacing: 6) {
                sourceMenu
                if store.isScanning {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                        .help("正在扫描资料库…")
                        .accessibilityLabel("正在扫描资料库")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(width: 176, height: 30)
            .background(palette.controlBG.opacity(0.38))
            .padding(.leading, 12)

            if RenderMode.isOffscreen {
                Spacer(minLength: 12)
            } else {
                WindowDragHandle()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 6) {
                toolbarButton("locate", symbol: "music.note", help: "定位到当前播放",
                              enabled: player.currentTrack != nil) {
                    guard let id = player.currentTrack?.id else { return }
                    store.selectedSection = .library
                    store.selectedTrackID = id
                    store.reveal(trackID: id, force: true)
                }

                toolbarButton("spectrum", symbol: "square.grid.2x2", help: "显示/隐藏频谱") {
                    appearance.showsSpectrum.toggle()
                }

                optionsMenu
            }
        }
        .padding(.trailing, L.trailingPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.windowBG)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.separator).frame(height: 1)
        }
    }

    // MARK: - View switcher

    /// Flat 48pt icon tabs with a permanent blue underline on the active view,
    /// as in the foobox reference. Buttons keep VoiceOver names and allow the
    /// offscreen render path to draw the same strip without AppKit controls.
    @ViewBuilder
    private var modePicker: some View {
        let active = store.selectedSection == .library ? store.viewMode : nil
        HStack(spacing: 0) {
            ForEach(Self.modes, id: \.0) { mode, symbol, title in
                let isActive = active == mode
                Group {
                    if RenderMode.isOffscreen {
                        Image(systemName: symbol)
                            .font(.system(size: L.symbolSize, weight: .light))
                            .foregroundStyle(isActive ? Theme.textStrong : Theme.text.opacity(0.72))
                            .frame(width: L.tabWidth, height: 52)
                            .overlay(alignment: .bottom) {
                                if isActive { Rectangle().fill(palette.accent).frame(height: L.underlineHeight) }
                            }
                    } else {
                        Button {
                            store.selectedSection = .library
                            store.viewMode = mode
                            // Each mode owns its grouping, so a leftover column
                            // sort would silently override it.
                            store.sortColumn = nil
                            store.sortAscending = true
                            store.scrollTarget = nil
                        } label: {
                            Image(systemName: symbol)
                                .font(.system(size: L.symbolSize, weight: .light))
                                .foregroundStyle(isActive ? Theme.textStrong : Theme.text.opacity(0.72))
                                .frame(width: L.tabWidth, height: 52)
                                .background(
                                    hoveredKey == mode.rawValue
                                        ? Color.white.opacity(0.06) : .clear
                                )
                                .overlay(alignment: .bottom) {
                                    if isActive { Rectangle().fill(palette.accent).frame(height: L.underlineHeight) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { hovering in
                            if hovering { hoveredKey = mode.rawValue }
                            else if hoveredKey == mode.rawValue { hoveredKey = nil }
                        }
                    }
                }
                .help(title)
                .accessibilityLabel(title)
            }
        }
    }

    // MARK: - Library source

    @ViewBuilder
    private var sourceMenu: some View {
        if RenderMode.isOffscreen {
            HStack(spacing: 5) {
                Image(systemName: "cylinder.split.1x2").font(.system(size: 11))
                Text(store.sourceName).font(.system(size: 12))
            }
            .foregroundStyle(Theme.textSecondary)
        } else {
            Menu {
            Text(store.sourceName)
            Divider()
            Button("导入音乐文件夹…") { store.chooseFolder() }
                .keyboardShortcut("o", modifiers: .command)
            Button("载入示例资料库") { store.loadDemoLibrary() }
                .disabled(store.isDemoLibrary)
            if !store.isDemoLibrary {
                Button("移除已导入的资料库") { store.clearImportedLibrary() }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cylinder.split.1x2")
                    .font(.system(size: 11))
                Text(store.sourceName)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(Theme.textSecondary)
        }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .focusable(false)
            .fixedSize()
        }
    }

    // MARK: - Toolbar items

    @ViewBuilder
    private var optionsMenu: some View {
        if RenderMode.isOffscreen {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: L.symbolSize))
                .foregroundStyle(Theme.text.opacity(0.86))
        } else {
            Button {
                showsOptions.toggle()
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: L.symbolSize))
                    .foregroundStyle(Theme.text.opacity(0.86))
                    .frame(width: L.controlSize, height: L.controlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityLabel("更多操作")
            .popover(isPresented: $showsOptions, arrowEdge: .bottom) {
                AppearancePanel()
                    .environmentObject(store)
                    .environmentObject(player)
                    .environmentObject(appearance)
            }
        }
    }

    /// One borderless toolbar button: 28pt hit target, rounded hover fill, no
    /// focus ring (space keeps toggling playback).
    private func toolbarButton(
        _ key: String,
        symbol: String,
        help: String,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredKey == key
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: L.symbolSize, weight: .regular))
                .foregroundStyle(enabled ? (hovered ? Theme.textStrong : Theme.text.opacity(0.86))
                                         : Theme.textDim.opacity(0.6))
                .frame(width: L.controlSize, height: L.controlSize)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered && enabled ? Color.white.opacity(0.09) : .clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!enabled)
        .onHover { hovering in
            if hovering { hoveredKey = key } else if hoveredKey == key { hoveredKey = nil }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The ⋯ popover: follow-playback, the two backdrop sliders, the artwork
/// backdrop switch and the track-change banner switch. A popover (not a menu)
/// because menus cannot hold sliders.
struct AppearancePanel: View {
    @Environment(\.palette) private var palette
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var appearance: AppearanceSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toggleRow("跟随播放滚动", isOn: $store.followsPlayback)

            Divider().padding(.vertical, 6)

            sliderRow(
                "背景模糊",
                value: $appearance.backgroundBlur,
                range: AppearanceSettings.blurRange,
                readout: "\(Int(appearance.backgroundBlur)) px"
            )
            sliderRow(
                "背景透明度",
                value: $appearance.backgroundOpacity,
                range: AppearanceSettings.opacityRange,
                readout: "\(Int(appearance.backgroundOpacity * 100))%"
            )
            sliderRow(
                "歌词字号",
                value: $appearance.lyricsFontSize,
                range: AppearanceSettings.lyricsFontRange,
                readout: String(format: "%.1f pt", appearance.lyricsFontSize)
            )
            toggleRow("显示频谱", isOn: $appearance.showsSpectrum)
            toggleRow("背景显示专辑封面", isOn: $appearance.usesArtworkBackdrop)

            Divider().padding(.vertical, 6)

            toggleRow("切歌时显示通知", isOn: $appearance.notifyOnTrackChange)
        }
        .padding(.vertical, 8)
        .frame(width: 236)
        .background(palette.columnHeader)
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.checkbox)
            .font(.system(size: 12.5))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }

    private func sliderRow(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        readout: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.system(size: 12.5))
                Spacer()
                Text(readout)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(Theme.textDim)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}
