# 音乐排序与正在播放选中 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 资料库默认排序统一为 `专辑艺术家 → 年代降序（未知年份最后）→ 专辑名 → Disc → Track → 标题`；任何曲目开始播放时，选中行自动跟随正在播放的曲目。

**Architecture:** `LibraryStore` 增加可复用的静态比较器 `libraryOrder(_:_:)`，供 `computeGroups` 的组内/分组排序与 `sortedTracks(by: .trackNumber)` 使用；`.mood` 视图保持原排序。`LibraryStore.trackDidStart(_:)` 负责「选中 → 计数 → 跟随滚动」，`RootView` 的 `player.onTrackStarted` 改为调用它。自检扩展 `libraryOrdered`、`checkArtistGroups`、`checkDiscOrder` 并新增 `checkPlayingSelection`。

**Tech Stack:** Swift 5.9 / macOS 14+、SwiftUI、现有 `--self-test` 无窗口自检（无 XCTest 目标）。

**Spec:** `docs/superpowers/specs/2026-12-15-library-sort-playing-selection-design.md`

## Global Constraints

- 排序键：`专辑艺术家（albumArtist 为空用 artist） → 年代降序（新的在前；year <= 0 视为未知，排最后） → 专辑名升序 → Disc Number 升序 → Track Number 升序 → 标题升序`；文本比较用 `localizedStandardCompare`。
- 适用：资料库「播放列表」分组顺序与组内、专辑视图专辑头、艺术家/流派视图组内、`#` 列排序；`.mood`、`.stats`、历史、最常播放、其它列头排序不变。
- 播放选中（方案 A）：`LibraryStore.trackDidStart(_:)` 先 `selectedTrackID = track.id`，再 `notePlay(track)`，再 `reveal(trackID:)`；手动单击仍可临时改选，只有新曲目开始播放时才跟随。
- 不改 `notePlay` 现有计数/历史逻辑；不把纯选中变化引入 `DerivedKey`（避免重排）。
- 自检保留独立预期链，不直接调用被测比较器自证；自检 42 → 43 项。
- 构建 `swift build` 期望 `Build complete!`；快速自检 `./.build/debug/MusicApp --self-test /tmp/no-such-music-folder` 输出 `selftest: PASS (...)`；离屏渲染 `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png` 输出 `rendered ...`。
- 代码注释英文、UI 文案中文，风格与现有文件一致。

## Review Focus

- 同一艺术家多张专辑按年代降序（新在前），同年按专辑名升序，未知年份（0）排最后（Task 1 合成数据测试覆盖）。
- 多碟专辑内 Disc → Track 升序不被打乱（Task 1 `checkDiscOrder` 原数据 + 新数据覆盖）。
- `.mood` 视图排序不受新链影响（`.mood` 分支保留原 group sort 与组内 album→disc→track）。
- 手动点选其它行后，下一次曲目开始必须把选中行拉回正在播放行；「跟随播放滚动」关闭时只停滚动、选中仍跟随（Task 2 测试覆盖选中跟随；`reveal` 既有行为保持）。
- 列头 `#` 排序与默认分组顺序一致（Task 1 `checkColumnSort` 用同一预期链覆盖）。

---

### Task 1: 统一默认排序链（LibraryStore）与自检/README

**Files:**
- Modify: `Sources/MusicApp/Library.swift`
- Test: `Sources/MusicApp/SelfTest.swift`
- Modify: `README.md`（排序相关段落）

**Interfaces:**
- Produces: `static func libraryOrder(_ a: Track, _ b: Track) -> Bool`（`LibraryStore` 内，供 `computeGroups` / `sortedTracks` / 测试调用）

- [ ] **Step 1: 改写失败测试**

在 `SelfTest.swift`：

1) 把 `libraryOrdered(_ a: Track, _ b: Track) -> Bool` 改为新预期链（独立实现，不调用 `LibraryStore.libraryOrder`）：

```swift
private static func libraryOrdered(_ a: Track, _ b: Track) -> Bool {
    let artistA = LibraryStore.libraryArtist(a), artistB = LibraryStore.libraryArtist(b)
    if artistA != artistB { return artistA.localizedStandardCompare(artistB) != .orderedDescending }
    let aKnown = a.year > 0, bKnown = b.year > 0
    if aKnown != bKnown { return aKnown }
    if aKnown, a.year != b.year { return a.year > b.year }
    let album = a.album.localizedStandardCompare(b.album)
    if album != .orderedSame { return album == .orderedAscending }
    if a.discNumber != b.discNumber { return a.discNumber < b.discNumber }
    if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
    return a.title.localizedStandardCompare(b.title) != .orderedDescending
}
```

2) `checkArtistGroups` 的组内校验改为新链 + 专辑块连续：

```swift
        for i in 1..<tracks.count {
            let a = tracks[i - 1], b = tracks[i]
            if !libraryOrdered(a, b) {
                print("selftest: artist group \(group.album) order broken at \(i): \(describe(a)) → \(describe(b))")
                return false
            }
            if a.albumKey != b.albumKey {
                if seenAlbums.contains(b.albumKey) {
                    print("selftest: artist group \(group.album) album blocks interleaved at \(i): \(b.album)")
                    return false
                }
                seenAlbums.insert(a.albumKey)
            }
        }
```

（`seenAlbums` 改为 `Set<String>` 存 `albumKey`；结尾打印改为 "artist groups ordered album artist → year desc → album → disc → track"。）

3) `checkOrder` 与 `checkColumnSort` 的打印文案改为 `album artist → year desc → album → disc → track`。

4) `checkDiscOrder` 扩展 `make` 签名与断言数据：

```swift
    private static func checkDiscOrder() -> Bool {
        let store = makeStore()
        func make(_ title: String, _ disc: Int, _ track: Int, album: String = "Box Set",
                  year: Int = 0, albumArtist: String = "Aimer") -> Track {
            var t = Track(title: title, artist: "Aimer", albumArtist: albumArtist, album: album,
                          trackNumber: track, discNumber: disc)
            t.year = year
            return t
        }
        store.tracks = [
            make("L2", 2, 2), make("L1", 1, 2), make("R1", 1, 1, album: "Another"),
            make("L3", 2, 1), make("L0", 1, 1)
        ]
        store.selectedSection = .library
        store.viewMode = .playlist
        let order = store.allVisibleTracks.map { "\($0.album)-\($0.discNumber)-\($0.trackNumber)" }
        let want = ["Another-1-1", "Box Set-1-1", "Box Set-1-2", "Box Set-2-1", "Box Set-2-2"]
        guard order == want else {
            print("selftest: disc order wrong: \(order) want \(want)")
            return false
        }
        // 专辑艺术家 → 年代降序（未知年份最后） → 专辑名 → Disc → Track
        store.tracks = [
            make("Y2015B", 1, 1, album: "Album B", year: 2015),
            make("Y2015A", 1, 1, album: "Album A", year: 2015),
            make("Y2010", 1, 1, album: "Zzz Old", year: 2010),
            make("YNone", 1, 1, album: "Aaa Unknown", year: 0),
            make("OtherArtist", 1, 1, album: "Album A", year: 2000, albumArtist: "B")
        ]
        let yearOrder = store.allVisibleTracks.map { "\(LibraryStore.libraryArtist($0))-\($0.year)-\($0.album)" }
        let wantYears = ["Aimer-2015-Album A", "Aimer-2015-Album B", "Aimer-2010-Zzz Old",
                         "Aimer-0-Aaa Unknown", "B-2000-Album A"]
        guard yearOrder == wantYears else {
            print("selftest: year order wrong: \(yearOrder) want \(wantYears)")
            return false
        }
        print("selftest: multi-disc album ordered disc → track; library ordered album artist → year desc → album")
        return true
    }
```

- [ ] **Step 2: 运行确认失败**

Run: `swift build 2>&1 | tail -5 && ./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)|order broken|year order|disc order"`
Expected: 构建通过但自检失败（`order broken` / `year order wrong` 等，`selftest: FAIL`）。

- [ ] **Step 3: 实现 `Library.swift` 排序改动**

1) 在 `libraryArtist(_:)` 附近新增：

```swift
    /// Canonical library order, shared by the album grouping, the artist/genre
    /// in-group order and the `#` column sort: album artist ascending, release
    /// year descending (unknown years sink to the bottom), album title
    /// ascending, then disc and track number.
    static func libraryOrder(_ a: Track, _ b: Track) -> Bool {
        let artist = libraryArtist(a).localizedStandardCompare(libraryArtist(b))
        if artist != .orderedSame { return artist == .orderedAscending }
        let aKnown = a.year > 0, bKnown = b.year > 0
        if aKnown != bKnown { return aKnown }
        if aKnown, a.year != b.year { return a.year > b.year }
        let album = a.album.localizedStandardCompare(b.album)
        if album != .orderedSame { return album == .orderedAscending }
        if a.discNumber != b.discNumber { return a.discNumber < b.discNumber }
        if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
        return a.title.localizedStandardCompare(b.title) == .orderedAscending
    }
```

2) `computeGroups` 组内排序：`.mood` 保持原 `album → disc → track → title` 比较器；其余视图改为 `items.sorted(by: Self.libraryOrder)`：

```swift
            let songs: [Track]
            if viewMode == .mood {
                songs = items.sorted { a, b in
                    let album = a.album.localizedStandardCompare(b.album)
                    if album != .orderedSame { return album == .orderedAscending }
                    if a.discNumber != b.discNumber { return a.discNumber < b.discNumber }
                    if a.trackNumber != b.trackNumber { return a.trackNumber < b.trackNumber }
                    return a.title.localizedStandardCompare(b.title) == .orderedAscending
                }
            } else {
                songs = items.sorted(by: Self.libraryOrder)
            }
```

3) `computeGroups` 的 `result.sort` 中，`.playlist` 与 `.albums` 合并为同一比较（专辑艺术家 → 年代降序未知最后 → 专辑名升序 → 首曲目号）；`.mood`、`.artists/.genres/.stats` 保持不变：

```swift
            case .playlist, .albums:
                let artist = a.albumArtist.localizedStandardCompare(b.albumArtist)
                if artist != .orderedSame { return artist == .orderedAscending }
                let aKnown = a.year > 0, bKnown = b.year > 0
                if aKnown != bKnown { return aKnown }
                if aKnown, a.year != b.year { return a.year > b.year }
                let name = a.album.localizedStandardCompare(b.album)
                if name != .orderedSame { return name == .orderedAscending }
                return (a.tracks.first?.trackNumber ?? 0) < (b.tracks.first?.trackNumber ?? 0)
```

4) `sortedTracks(by:from:)` 的 `.trackNumber` 分支改为 `return Self.libraryOrder(a, b)`（注释同步为 "The natural library order: album artist, year desc, album, disc, track."）。

- [ ] **Step 4: 更新 `README.md` 排序说明**

- 「多碟专辑」节：`排序键一直是「艺人 → 专辑 → 碟号 → 音轨号」` 改为 `排序键是「专辑艺术家（空则用艺术家）→ 年代降序（未知年份排最后）→ 专辑名 → 碟号 → 音轨号」`。
- 「列头排序」表 `#` 行：排序键改为 `专辑艺术家 → 年代降序 → 专辑名 → 光盘号 → 音轨号`。
- 默认分组段落改为：`默认（不点任何列头）的专辑分组顺序是 **专辑艺术家 → 年代降序（未知年份最后）→ 专辑名**，组内按 **光盘号 → 音轨号**；点 # 只是把同一顺序摊平成一个列表。「专辑」视图的专辑头同样按此顺序。`
- 艺术家/流派组内段落改为：`组内顺序是 **专辑艺术家 → 年代降序 → 专辑名 → 光盘号 → 音轨号**：每张专辑的曲目连在一起，不会出现「所有专辑的第 1 首堆在最上面」。`

- [ ] **Step 5: 运行测试确认通过并提交**

Run: `swift build 2>&1 | tail -5 && ./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)"`
Expected: `Build complete!`；`selftest: PASS (...)` 全部 true。

```bash
git add Sources/MusicApp/Library.swift Sources/MusicApp/SelfTest.swift README.md
git commit -m "资料库排序：专辑艺术家→年代降序→专辑名，组内按碟号/音轨号"
```

---

### Task 2: 正在播放曲目自动选中跟随

**Files:**
- Modify: `Sources/MusicApp/Library.swift`
- Modify: `Sources/MusicApp/MusicApp.swift`
- Test: `Sources/MusicApp/SelfTest.swift`
- Modify: `README.md`

**Interfaces:**
- Consumes: `LibraryStore.notePlay`, `LibraryStore.reveal`, `PlayerEngine.onTrackStarted`（现有）。
- Produces: `func trackDidStart(_ track: Track)`（`LibraryStore`）。

- [ ] **Step 1: 写失败测试**

在 `SelfTest.swift` 新增（`wait` 之前）并在 `runIfRequested()` 接入 `let okPlayingSelection = checkPlayingSelection()`、加入 `ok` 链与汇总括号 `playingselection=\(okPlayingSelection)`：

```swift
    private static func checkPlayingSelection() -> Bool {
        let store = makeStore()
        let a = Track(title: "First", artist: "A", albumArtist: "A", album: "Album",
                      trackNumber: 1, duration: 30)
        let b = Track(title: "Second", artist: "A", albumArtist: "A", album: "Album",
                      trackNumber: 2, duration: 30)
        store.tracks = [a, b]
        let player = PlayerEngine(defaults: playerDefaults)
        player.playMode = .repeatAll
        player.onTrackStarted = { track in store.trackDidStart(track) }
        store.selectedTrackID = b.id

        player.play(a, in: [a, b])
        guard store.selectedTrackID == a.id else {
            print("selftest: playing selection FAIL start did not select playing track")
            return false
        }
        player.next()
        guard store.selectedTrackID == b.id else {
            print("selftest: playing selection FAIL next did not select new track")
            return false
        }
        store.selectedTrackID = a.id
        player.next()
        guard store.selectedTrackID == a.id else {
            print("selftest: playing selection FAIL wrap did not select playing track")
            return false
        }
        guard (store.track(id: a.id)?.playCount ?? 0) >= 2 else {
            print("selftest: playing selection FAIL play count did not follow starts")
            return false
        }
        player.stop()
        return true
    }
```

- [ ] **Step 2: 运行确认失败**

Run: `swift build 2>&1 | tail -15`
Expected: 编译失败（`value of type 'LibraryStore' has no member 'trackDidStart'`）。

- [ ] **Step 3: 实现 `trackDidStart` 与 RootView 回调**

`Library.swift` 在 `notePlay` 旁新增：

```swift
    /// The player started `track` (manual play, next/previous, auto-advance,
    /// shuffle, repeat, resume): make it the selected row, bump the play count
    /// and scroll it into view when follow-playback is on.
    func trackDidStart(_ track: Track) {
        selectedTrackID = track.id
        notePlay(track)
        reveal(trackID: track.id)
    }
```

`MusicApp.swift` 的 `RootView` 中把：

```swift
        player.onTrackStarted = { track in
            store.notePlay(track)
            // Auto-advance at the end of a song (and explicit next/previous) keeps
            // the playing row in view instead of leaving the list where it was.
            store.reveal(trackID: track.id)
        }
```

替换为：

```swift
        player.onTrackStarted = { track in
            // Selection follows the playing track (manual play, next/previous,
            // auto-advance); reveal still honours follow-playback scroll.
            store.trackDidStart(track)
        }
```

- [ ] **Step 4: 更新 `README.md`**

- 找到 `顺序 / 列表循环 / 随机下切歌时，表格会自动滚动到新的播放行（「跟随播放滚动」可关）；选中行不跟着跳，方便你继续翻列表。` 改为：`顺序 / 列表循环 / 随机下切歌时，选中行自动切到正在播放的曲目，并按「跟随播放滚动」滚动到它（关掉开关只停滚动，选中行照样跟随）。手动点选别的行可临时移开，下一首开始又会回到正在播放。`
- 自检项数 `42 项` → `43 项`（两处：功能表「工程」行与「无窗口自检」段落；如字体小节/其它处有 42 也一并核对）。

- [ ] **Step 5: 构建、自检、渲染验证并提交**

Run: `swift build 2>&1 | tail -5 && ./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)"`
Expected: `Build complete!`；`selftest: PASS (... playingselection=true ...)`，原有检查全 true。

Run: `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png 2>&1 | tail -3`
Expected: `rendered /tmp/lyrics-ui.png`。

```bash
git add Sources/MusicApp/Library.swift Sources/MusicApp/MusicApp.swift Sources/MusicApp/SelfTest.swift README.md
git commit -m "播放选中：切歌时选中行自动跟随正在播放曲目"
```
