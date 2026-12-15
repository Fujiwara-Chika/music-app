# 歌词功能设计（LRC + 网易云在线获取）

日期：2026-12-15
状态：待批准

## 意图与原因

右侧「正在播放」面板在频谱图（`SpectrumView`）上方留有一块空白区，现在是静态的示例歌词（只有示例库「キズナ」有内容）。目标是把这块区域变成真正可用的歌词区：

- 参考 LyricsX（LyricsKit）的体验：带时间轴的歌词逐行高亮，随播放自动居中滚动，点击某行跳到对应进度。
- 真实曲库的歌词来源按优先级：**同名 `.lrc` 文件 → 音频内嵌歌词标签 → 网易云在线搜索**（用户明确选择网易云作为在线源）。
- 联网自动获取并缓存；提供手动「搜索歌词…」纠正匹配。
- 保持这个 App 的定位：无第三方依赖、体积小、播放时低 CPU、离线也能用。

## 目标

1. 播放或选中曲目时，右侧面板频谱上方显示该曲歌词。
2. 带时间轴（LRC）时：当前行高亮、自动滚动居中、点击行 `player.seek(to:)`。
3. 无时间轴时：静态居中显示、可滚动、不高亮、不可点击跳转。
4. 来源顺序：同名 `.lrc` → 内嵌标签（USLT / `©lyr`）→ 网易云自动搜索。前一步命中就不联网。
5. 网易云结果落盘缓存，同一首只查一次；手动选定的候选优先于自动结果并持久化。
6. 菜单提供「搜索歌词…」，弹出候选列表供手动替换。
7. 示例库「キズナ」带时间轴歌词，用模拟时钟也能看到滚动高亮。
8. `--self-test` 增加离线用例：LRC 解析、候选排序、网易云 JSON 解码夹具、缓存往返、侧车文件发现。

## 非目标（本轮不做）

- 翻译歌词（`tlyric`）显示。接口已确认可同请求返回，结构上留口，本轮不显示。
- 逐字歌词（QRC / KRC / YRC）与卡拉 OK 逐字动画。
- LRCLIB 等其它在线源；网易云登录账号、VIP 解锁。未登录拿不到的词按「未找到」处理。
- 歌词编辑、导出、字体/字号设置、全局偏移调节。

## 反目标（真做成了也算失败）

- 歌词区把整窗或整个面板拖到 15 Hz 重绘（现有面板特意不订阅 `ProgressClock`）。
- 首次扫描或冷启动变慢：不在 `Library.parse` / 扫描里读歌词，不把歌词写进 `library.json`。
- 网络失败弹窗、阻塞播放、或每首歌反复重试刷请求。

## 现状（相关代码）

- `Sources/MusicApp/Views/NowPlayingPanel.swift`：`lyrics` 视图（约 203–239 行）渲染 `Track.lyricist / composer / lyrics` 静态文本，位于 `Spacer(minLength: 12)` 与 `SpectrumView().frame(height: 36)` 之间；`Layout.lyricsBottom = 45`。
- `Sources/MusicApp/Models.swift`：`Track` 已有 `lyricist`、`composer`、`lyrics: [String]`（Codable，快照 `SnapshotWriter.version = 2`）。
- `Sources/MusicApp/TransportState.swift`：`ProgressClock`（15 Hz）、`PlaybackCursor`、`SpectrumBands`、`ArtworkTicker`，通过 `MusicAppMain` 注入环境（`MusicApp.swift:27-32`）。
- `Sources/MusicApp/Player.swift`：`progress` 读写 `clock.progress`；`seek(to:)` 对 AVAudioPlayer 与模拟时钟都生效；`currentTrack` 在 `start()` 变更。
- `Sources/MusicApp/Library.swift`：`LibraryStore.parse`（`nonisolated static`）用 `AVURLAsset` 读标签；`NowPlayingPanel.track` 取 `player.currentTrack`（库内回读）否则 `store.selectedTrack`。
- `Sources/MusicApp/MusicApp.swift`：菜单项在 `.commands`；`SnapshotWriter.defaultDirectory` 支持 `MUSIC_CACHE_DIR` 覆盖（`SnapshotWriter.swift:35`）。
- `Sources/MusicApp/SelfTest.swift`：无窗口自检，现有 34 项。

## 方案选择（Approaches）

考虑过三种在线歌词做法：

1. 只接 LRCLIB（无需鉴权、标准 LRC）。
2. **只接网易云（用户选定）**：搜索 + 取词两个公开 HTTP 接口，无需加密/登录，返回标准 LRC，中文/日文曲库覆盖好。
3. 多源聚合（LRCLIB + 网易云 + QQ/酷狗，像 LyricsX 的 provider 链）：覆盖最广但要处理 QRC/KRC 解密与非官方接口维护。

**已定：第 2 种。** 实现内核保持一个小的 `LyricsProvider` 协议形状（参数是歌名/艺术家/时长/专辑），未来加源只加一个文件。

网易云接口（2026-12-15 实测，本机直连可用）：

- 搜索：`GET https://music.163.com/api/search/get/web?csrf_token=&s=<query>&type=1&offset=0&total=true&limit=<N>`
  - 响应 `result.songs[]`：`id`(Int)、`name`、`artists[].name`、`album.name`、`duration`(毫秒)、`fee`、可选 `alias` / `transNames`。
- 取词：`GET https://music.163.com/api/song/lyric?os=pc&id=<id>&lv=-1&kv=-1&tv=-1`
  - 响应 `lrc.lyric`（标准 LRC 文本）、`tlyric.lyric`（翻译，本轮不用）、`lyricUser`。
  - 部分歌曲返回空字符串、`[00:00.00]暂无歌词` 或纯音乐提示（`[00:05.00]纯音乐，请欣赏`）；部分老 id 返回 `uncollected: true` 且无词。这些一律视为「无结果」。
- 请求头：普通浏览器 `User-Agent` + `Referer: https://music.163.com/`。实测不带 Cookie 即可。

## 设计

### 1. 数据模型（新文件，如 `Sources/MusicApp/Lyrics/LyricDocument.swift`）

```swift
struct LyricLine: Hashable {
    let time: TimeInterval     // 相对曲目起点的秒；无时间轴时为 0
    let text: String
}

enum LyricSource: Hashable {
    case demo                  // 示例库 Track.lyrics
    case sidecarLRC            // 同名 .lrc
    case embedded              // 内嵌标签
    case netEase(id: Int, title: String, artist: String) // 在线取得
}

struct LyricDocument: Hashable {
    var lines: [LyricLine]     // 已按时间升序（无时间轴时保持原文顺序）
    var hasTimeline: Bool      // 是否来自时间标签
    var source: LyricSource
}
```

- `LyricDocument.lineIndex(at time: TimeInterval) -> Int?`：二分查「最后一个 `time <= t` 的行」（与 LyricsKit `subscript(position)` 同语义）。播放早于第一行返回 `nil`（不高亮），播放到末尾后保持最后一行高亮。无时间轴返回 `nil`。
- `Track` 结构不改、快照版本不升：歌词不进 `library.json`。示例库歌词仍放 `Track.lyrics`（见 §7）。

### 2. LRC 解析器 `LRC.parse(_ text: String) -> LyricDocument?`

参考 LyricsKit `LyricsCore/RegexPattern.swift` 与 `Lyrics.swift`：

- 时间标签：`[mm:ss]`、`[mm:ss.xx]`、`[mm:ss.xxx]`（允许前导空白；`mm` 可多位）。一行多个时间标签（`[00:10.00][01:20.00]词`）展开为多行。
- ID 标签：`[ti:…]`、`[ar:…]`、`[al:…]`、`[by:…]`、`[offset:±ms]`、`[length:…]`。`offset` 按 LyricsX 约定应用在行时间上：`line.time = raw - offset/1000`（正值使歌词提前显示）。
- 行内翻译 `【…】` 与逐字 `<mm:ss.xx>` 标签：本轮不展示；解析时把它们从行文本中剥离或原样保留均可，但不得让它们破坏行文本（建议保留正文，忽略附件）。
- 无任何时间标签的文本：按行拆成 `time = 0`，`hasTimeline = false`；过滤纯空白行。
- 无效/空输入返回 `nil`；内容只有占位串（`暂无歌词`，或整份文本是纯音乐提示）返回 `nil`。
- 文件可能是 UTF-8（带/不带 BOM）、UTF-16、GB18030：读取时尝试 UTF-8 → UTF-16 → GB18030 回退。

### 3. 本地来源加载（`LyricsResolver` / `LyricsLoader`）

按顺序，命中即停：

1. **示例歌词**：`track.lyrics` 非空 → 拼成文本按 LRC 尝试解析（解析失败当纯文本 `hasTimeline = false`），来源 `.demo`。不联网。
2. **同名 `.lrc`**：仅当 `track.url != nil`。音频同目录、同 basename、`.lrc` 扩展名（大小写不敏感；如 `01 月光浴.flac` → `01 月光浴.lrc`）。读文件（off main）→ `LRC.parse`。文件不存在继续。
3. **内嵌歌词**：`AVURLAsset(url:)` 加载 metadata，匹配 ID3 `USLT`（`AVMetadataIdentifier.id3MetadataUnsynchronizedLyric`）及 iTunes `©lyr`（`AVMetadataIdentifier.iTunesMetadataLyrics`），取字符串 → `LRC.parse`（内嵌纯文本也接受）。读不到或无词继续。
4. **网易云在线**：见 §4。仅在自动路径且无缓存结果时发起。

所有异步解析/IO 不阻塞主线程；读取失败等同于「没有」，继续下一步。

**来源顺序全貌（优先级明确）**：手动选择缓存（`manual = true`）→ 示例 → 同名 `.lrc` → 内嵌 → 自动在线结果缓存 → 联网请求。即自动在线缓存永远不能盖过本地来源；用户加/改 `.lrc` 立刻生效。

### 4. 网易云客户端（`Sources/MusicApp/Lyrics/NetEaseClient.swift`）

- `struct NetEaseClient`（`Sendable` / 无状态，`URLSession` + `JSONDecoder`，超时约 10 秒）：
  - `search(query: String, limit: Int = 10) async throws -> [NetEaseCandidate]`
  - `fetchLyric(id: Int) async throws -> String?`（返回 `lrc.lyric`；空/占位/纯音乐提示返回 `nil`）
- 候选模型：`struct NetEaseCandidate: Hashable { id, title, artist, album, duration: TimeInterval }`。
- 排序打分（纯函数，可单测）：`NetEaseRanking.rank(candidates, title:, artist:, duration:)`：
  - 规范化（大小写、全半角、首尾空白、括号/后缀如 `-Live ver.-` 不减分）后：标题相等 > 标题包含 > 其它；
  - 艺术家相等/包含加分（忽略大小写与分隔符）；
  - 时长差 ≤ 2 秒加分、≤ 10 秒小幅加分；越远越低；
  - 同分保持接口原顺序。
- **最低匹配门槛**：候选必须满足「规范化标题相等或互相包含」且「艺术家相等/包含 或 时长差 ≤ 10 秒（有艺术家且都能对上时可不看时长）」，否则视为低置信，不自动采用。自动路径按排序顺序尝试通过门槛的候选，取到有效歌词即停（**能取到有效歌词**才采用；最多试 3 个）。全部不通过 → 「暂无歌词」。
- 自动查询词：`"\(title) \(artist)"`（艺术家为空则仅 title）；`album` / `duration` 只用于排序，不进查询词。
- 占位识别集中在一个函数（`LyricsPlaceholder.isPlaceholder`），解析器与客户端共用。
- 网络错误类型：`.network` / `.decoding` / `.empty`，供手动弹窗显示原因；自动路径静默。

### 5. 缓存（磁盘 + 内存）

- 目录：`SnapshotWriter.defaultDirectory.appendingPathComponent("lyrics", isDirectory: true)`（即 `~/Library/Application Support/local.aria.music/lyrics/`，且随 `MUSIC_CACHE_DIR` 测试覆盖走）。
- **缓存键**：文件曲目用规范化路径的指纹（SHA-256 十六进制前 32 位），示例曲目用 `demo-<trackID>`。这样重新导入同一文件夹（会分配新 trackID）仍能命中旧缓存；同一路径换了文件则靠下面的标签指纹判旧。
- 一条缓存记录 `LyricCacheRecord: Codable`：`key: String`、`title: String`、`artist: String`（标签指纹，读回时若与当前曲目不一致则视为过期忽略）、`source: String`（`netEase`/`sidecar`/`embedded`/`demo`）、`netEaseID: Int?`、`manual: Bool`、`text: String`（原始 LRC 文本）、`updatedAt: Date`。文件名用 `<key>.json`。
- 自动路径：切歌时先读内存 LRU（最近 8 份已解析文档）→ 磁盘缓存中的手动记录（`manual = true` 直接采用，不再查网）→ 走 §3 本地三源 → 磁盘缓存中的自动在线结果 → 联网。
- **负结果与失败**：不写盘。会话内内存记一份 `未找到`（按缓存键，切回同一首不重复请求，直到重启 App）；网络失败也仅在内存记 5 分钟内不重试。避免离线时翻歌反复打网络，也避免把暂时缺词永久钉死。
- 在线结果/手动选择拿到后写盘；写盘失败不影响显示（静默）。
- `clearImportedLibrary()` **不清理**歌词缓存（按路径指纹键，重新导入同曲可复用）。歌词缓存不参与内存压力释放流程。

### 6. 控制器 `LyricsController: ObservableObject`（`@MainActor`）

放在 `MusicAppMain` 与 `store`/`player` 平级作为 `@StateObject`，注入环境（菜单项和面板都要用）。

```swift
enum LyricsStatus: Equatable {
    case idle
    case loading           // 正在解析本地或请求网易云
    case loaded            // document != nil
    case empty             // 确认没有歌词
    case failed(String)    // 仅手动搜索时展示
}

@Published private(set) var status: LyricsStatus = .idle
@Published private(set) var document: LyricDocument?
@Published private(set) var candidates: [NetEaseCandidate] = []
@Published private(set) var isSearching: Bool = false
```

- `func trackChanged(_ track: Track?)`：由 `RootView`（或 `NowPlayingPanel`）监听当前显示曲目（播放中的优先否则选中行）的 `id` 变化时调用。内部 `generation &+= 1` 取消过期结果（复用 scan 的做法）。
- 流程：手动记录/内存 LRU → 本地三源（示例/侧车/内嵌）→ 自动在线磁盘缓存 → 会话内“未找到/失败”短路 → 网易云自动（异步，最多试 3 个候选）→ 更新 `document`/`status`。
- `func search(_ track: Track, query: String) async`：手动搜索，填 `candidates`，`isSearching` 控制弹窗进度；错误写 `failed(message)`。
- `func choose(_ candidate: NetEaseCandidate, for track: Track) async`：取词、解析、更新 `document`、写磁盘缓存 `manual = true`。
- `func clearOverride(for track: Track)`（可选，弹窗里「恢复自动」；不做也行）。

### 7. 视图 `LyricsView`（`Sources/MusicApp/Views/LyricsView.swift`）

替换 `NowPlayingPanel` 现有 `lyrics` 静态块，位置不变：`Spacer(minLength: 12)` 之后、`SpectrumView` 之前；占用剩余高度（`frame(maxWidth: .infinity, maxHeight: .infinity)`），`clipped()`；`Layout.lyricsBottom` 调整为小间距（约 8）。

- 有 `lyricist` / `composer` 时：顶部固定两行小字（沿用现有样式：作词 `Theme.textSecondary`、作曲 `palette.accent`），不参与滚动。
- **带时间轴**：
  - `ScrollViewReader` + `ScrollView(.vertical, showsIndicators: false)`，每行 `Text` 居中；
  - 当前行：`palette.accent`（或 `Theme.textStrong`）加粗/略大；非当前行 `Theme.textSecondary.opacity(...)`；上下边缘 `mask` 渐隐；
  - 上下留白 = 视口一半高，使首尾行也能滚到居中；
  - 当前行变化时 `withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(index, anchor: .center) }`；
  - 点击行：`player.seek(to: line.time)`（不区分真实/模拟曲目，`Player.swift` 两者都支持）。
- **无时间轴**：静态居中文本、可滚动、`Theme.textSecondary`，不高亮、不可点。
- **空/加载中**：非常淡的一行字——加载中「正在获取歌词…」、确认没有「暂无歌词」；`idle` 不显示文字。
- **进度驱动与性能**：歌词视图单独一个子视图（如 `SyncedLyricsBody`）订阅 `@EnvironmentObject player.clock`，但**只有内部 `@State currentIndex` 变化时**才改状态（`onReceive` 里先算 `lineIndex(at:)`，相同直接 return）。`NowPlayingPanel` 其余部分不订阅 `ProgressClock`。无时间轴/加载中不订阅。行文本多时分页或限制滚动范围即可（`ScrollView` 已懒加载视觉外内容；每首歌词几十到百余行，LazyVStack 即可）。

### 8. 菜单与手动搜索界面

- `MusicApp.swift` 的 `.commands` 增加「歌词」菜单（或放进现有菜单，二者取一）：
  - `搜索歌词…`：打开 sheet（挂在 `RootView` 或 `NowPlayingPanel`，由一个 `@State showLyricsSearch` 控制；菜单需要访问该状态 → 放在 `MusicAppMain` 的 `@State`/`@StateObject` 或 `LyricsController` 的 `@Published var isSearchSheetPresented` 上，命令闭包直接设置）。
- Sheet 内容：当前曲名/艺术家；搜索框（预填 `title artist`，回车重搜）；候选列表（曲名 / 歌手 / 专辑 / `m:ss` 时长 / 是否当前匹配高亮）；点击一行即取词应用并关闭；正在搜索时显示进度；失败显示原因 + 重试。
- 菜单「搜索歌词…」仅在有当前曲目时可用。

### 9. 示例库与 Track 模型

- `Track` 不改字段、`SnapshotWriter.version` 不升。
- `DemoData.swift` 的「キズナ」把 `lyrics` 改成带时间标签的行（如 `"[00:22.00] たった一人で歩いてきたと思ったあの日"` 等，沿用现有四行歌词并分配时间点），`LyricsController` 对 `track.lyrics` 先按 LRC 解析——解析出时间轴即走同步模式，否则当纯文本。
- 现有 `SelfTest` 或渲染工具若依赖 `Track.lyrics` 内容，只改示例数据不影响断言。

### 10. 自检（`SelfTest.swift` 新增项，离线）

- `lyrics-parse`：多时间标签展开、`offset` 方向（正值提前）、ID 标签忽略、无时间轴纯文本、`暂无歌词`/纯音乐占位 → `nil`、空行过滤、UTF-8 BOM 字符串解析。
- `lyrics-lineindex`：`lineIndex(at:)` 在首行前 / 命中 / 行间 / 末尾 / 无时间轴的返回值。
- `lyrics-ranking`：构造候选列表断言排序（标题+艺术家+时长差），固定接口原顺序作同分裁决；并断言最低匹配门槛拒绝无关候选。
- `lyrics-netease-decode`：内嵌字符串夹具解码 search 与 lyric 响应（含 `lrc` 为空的字段缺失情况），不联网。
- `lyrics-sidecar`：临时目录建 `foo.flac`（空文件即可）+ `foo.lrc`，断言发现并解析；无 `.lrc` 时返回 nil。
- `lyrics-cache`：临时目录 SnapshotWriter 风格下写入/读回缓存记录，`manual = true` 的记录被读回且来源正确。

### 11. 边界与性能

- 切换曲目很快时：`generation` 守卫丢弃旧请求结果，不覆盖新曲歌词。
- 面板遮挡时：控制器照常只请求一次并缓存；无定时轮询。
- 扫描/冷启动：`Library.parse` 与 `LibraryStore` 不触碰歌词，首次扫描耗时不变。
- 隐私：网络只发 `歌名 艺术家` 查询词和歌曲 id，不发文件路径/用户名。
- 网络不可用/超时：自动路径沉默为「暂无歌词」，手动弹窗显示原因；不重试退避循环（一次请求一次结果）。
- 歌词来源优先级已明确，手动选择永远优先，且持久化。

## 我的决定（已替我拍板，检查时可推翻）

- 缓存键用路径指纹（而非 trackID），并用 title/artist 指纹判过期；负结果/网络失败只记内存，不写盘。
- 自动在线结果必须通过最低匹配门槛（标题对上 + 艺术家或时长对上），低置信不采用；自动缓存永远排在本地来源之后。

- 网易云不用加密 eapi 接口，直接用公开 `api/song/lyric`（实测无需登录返回完整 LRC；未收录/VIP 无词时按「无结果」）。
- 不做 `tlyric` 翻译显示，只在解析层和客户端保留字段读取的余地。
- 歌词缓存不写进 `library.json`，单独放 `Application Support/local.aria.music/lyrics/` 并按 `trackID` 命名；`clearImportedLibrary()` 不删歌词缓存。
- 手动选择即写入缓存并带 `manual = true`，覆盖自动结果。
- 点击时间轴歌词行即 `seek`；无时间轴不 seek。
- 无歌词文案「暂无歌词」、加载中文案「正在获取歌词…」，均为很淡的小字。
- 自动联网查是默认行为（先本地、再在线），同一首只自动查一次（成功后缓存）。
- 目录/文件划分（例如 `Sources/MusicApp/Lyrics/` 子目录）、具体渐隐/字号像素值、超时秒数、LRU 容量（既定 8）、日志文案由构建者定。

## 留给构建者

- 文件与类型拆分、视图细节与配色微调、渐隐蒙版实现方式、URLSession 配置细节、候选排序的具体权重数值（满足上面相对大小即可）、测试夹具内容。
