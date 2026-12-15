# 歌词字号调整 设计（短设计稿）

日期：2026-12-15
状态：待批准

## 意图与原因

歌词区（右侧面板频谱上方）的基准字号写死为 10.5pt、当前行 11.5pt，长段歌词偏小、不可读。用户希望在外观设置里增加字体调整选项。已确认范围：**只调歌词字号**，不放全局界面字号，也不加字体家族切换（方案 A；B 全局缩放需联动行高/列宽、破坏参考图版式；C 字体家族选择超出需求）。

## 目标

- 顶栏「⋯」外观弹窗（`AppearancePanel`）新增一行「歌词字号」滑块，范围 **8–20 pt**，默认 **10.5 pt**，实时生效、下次启动恢复。
- 歌词区所有文字按同一基准字号缩放：
  - 同步歌词普通行 = 基准字号；当前行 = 基准字号 + 1pt、semibold（保留现有层级）。
  - 无时间轴静态歌词、作词/作曲、状态文案（「正在获取歌词…」「暂无歌词」）与搜索面板中的歌词/说明文字用基准字号。
  - 行距/行间距保持现有固定值（8 / 10），不随字号变化；调大后自动换行，滚动锚点仍居中。
- 新增启动参数 `--lyrics-font-size <pt>`（只作用于本次启动，不写回 UserDefaults），便于截图/复现。
- 持久化到 `UserDefaults`（key `appearance.lyricsFontSize`），读回时钳制到范围。
- 自检补一项：范围钳制、持久化往返、启动覆盖不落盘（用一次性 `UserDefaults` suite）。

## 非目标

- 不改表格/侧栏/底栏/右面板其他文字字号、行高、列宽、`Metrics` 常量。
- 不加字体家族选择、不加全局字号缩放、不加逐曲目设置。
- 不改歌词获取/缓存/来源逻辑。

## 反目标

- 不能因为字号变化破坏参考图版式或导致歌词区溢出遮挡频谱。
- 不能让 `NowPlayingPanel` 订阅 `ProgressClock` 或因为字号/时钟产生额外高频重绘。
- 自检不能触碰用户真实 `UserDefaults`。

## 方案

用户已选 A：仅歌词字号滑块。对比过的 B（全局字号）需要重排表格行高/列宽/面板间距，代价和回归面大；C（字号 + 字体家族）超出本次需求。

## 设计

- `AppearanceSettings`（`Sources/MusicApp/AppearanceSettings.swift`）：
  - 新增 `static let lyricsFontRange: ClosedRange<Double> = 8...20`，默认 `10.5`。
  - `@Published var lyricsFontSize: Double`，`didSet` 写 `UserDefaults`（遵守现有 `isApplyingOverride` 守卫，启动覆盖不落盘），读回/赋值时钳制。
  - `init(defaults: UserDefaults = .standard)`，便于自检与现有 `Defaults` 用法一致；`defaults` 存为实例属性。
  - `applyLaunchOverrides()` 增加 `--lyrics-font-size <pt>`（与 `--opacity`/`--blur` 同模式）。
- `Typo`（`Theme.swift`）：保留现有 `Typo.lyrics`（10.5）作为默认值；新增 `static func lyrics(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { face(size, weight) }`（或直接 `Typo.face(size)`，实现细节留给计划，但歌词视图统一走 `appearance.lyricsFontSize`）。
- `LyricsView`（`Views/LyricsView.swift`）：
  - `@EnvironmentObject private var appearance: AppearanceSettings`，基准 `CGFloat(appearance.lyricsFontSize)`；当前行用基准 +1 且 semibold。
  - 作词/作曲、静态歌词、状态文字、`SyncedLyricsBody` 行文本全部用基准字号（`SyncedLyricsBody` 通过参数接收字号或环境对象；渲染/同步两条分支一致）。
  - `LyricsSearchSheet` 中引用 `Typo.lyrics` 的提示文案可沿用默认（非歌词区正文）——不作为本次必改项。
- `TopBar.swift` `AppearancePanel`：在背景滑块之后加一行 `sliderRow("歌词字号", value: $appearance.lyricsFontSize, range: AppearanceSettings.lyricsFontRange, readout: String(format: "%.1f pt", appearance.lyricsFontSize))`。
- 自检 `SelfTest.swift`：`checkAppearanceLyricsFont()`：用一次性 suite 构造 `AppearanceSettings(defaults:)`；默认 10.5；设 30 读回被钳到 20，设 2 钳到 8；重新构造读回持久化值；`applyLaunchOverrides` 的 `--lyrics-font-size 15` 生效但不写入 suite 持久值（需临时构造命令行参数——可用独立方法 `applyLaunchOverrides(arguments:)` 接收数组，默认 `CommandLine.arguments`，便于测试）。
- 验证：`swift build`；`--self-test` 全部 PASS（新增 `lyricsfont=true`）；`--render-ui` 在默认与 `--lyrics-font-size 16` 下均能生成图（确认字号变化且版式不破）。
- README：外观条目提及「歌词字号」滑块；自检项数 41 → 42。

## 留给构建者

- 具体格式化（`%.1f pt` 或整数显示）、辅助函数命名与视图内部拆分。
