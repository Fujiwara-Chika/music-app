# 频谱丝滑显示 设计稿（方案 A：60fps 显示循环 + 时间型弹道）

日期：2026-12-15
状态：待批准

## 意图与原因

当前频谱只在分析结果到达时重绘：`PlayerEngine` 定时器 15 Hz、`requestSpectrum` 节流到 12 Hz，`SpectrumView` 的 `Canvas` 仅在 `bands.values` 变化时重绘，没有 60 fps 插值/平滑，所以肉眼是 12 Hz 跳跃。参考 GitHub 上成熟项目（pcwilliams/spectrum、jonjaques/synesthia、charlie0129/audio-insight）：**分析 ~20–47 Hz 与显示 60–120 fps 解耦，渲染端每帧按 `dt` 做时间型 attack/release 与峰值弹道，在不可变快照上平滑**。用户已选方案 A：保留 SwiftUI Canvas 与 LED 分段风格，不引入 Metal；先把刷新率、平滑与绘制成本做到位。

## 目标

1. **分析端**：`SpectrumAnalyzer` 输出带时间戳意义的**未平滑原始目标频带**（vDSP FFT、块缓存、频带映射不变）；`PlayerEngine` 以约 30 Hz 请求分析（独立频谱定时器，仍单请求在途），完成回调在主线程写入 `SpectrumBands`。
2. **显示端**：`SpectrumView` 用 `TimelineView(.animation)` 跟随屏幕刷新（约 60 fps），每帧拉取 `SpectrumBands` 最新目标，交给 `SpectrumMeterModel.advance(now:targets:)` 做时间型弹道，再把结果画进 `Canvas`。
3. **时间型弹道**（`SpectrumMeterModel`，纯逻辑、可测）：
   - attack：`alpha = 1 - exp(-dt / 0.018)`（起音快，抓瞬态）
   - release：`alpha = 1 - exp(-dt / 0.24)`（回落慢、顺滑）
   - 峰值保持：`levels >= peaks` 时 `peaks = levels`、`hold = 0.7s`、`fallSpeed = 0`；保持结束后 `fallSpeed += 1.1 * dt`、`peaks = max(levels, peaks - fallSpeed * dt)`（先慢后加速下落）
   - `dt` 钳制到 `0...0.05`，首帧不产生跳变；`reset()` 归零。
4. **绘制优化**：保留 56 列、2.6pt 柱宽、1.25pt 高 / 1.6pt 间距的 LED 小格与峰值格；按「行」批量建 `Path`（每行一个填充，约 22 次填充替代约 1200 次逐格 `Path(roundedRect:)` + 颜色插值），颜色每帧只算 ~22 个小格颜色。
5. **省电/不空转**：`TimelineView` 在 `!cursor.isPlaying` 或窗口被遮挡（`bands.isVisible == false`）时 `paused: true`；暂停语义与现在一致（画面停在最后一帧）。`RenderMode.isOffscreen` 走静态 Canvas 分支（ImageRenderer 不能布局 `TimelineView`），离屏图仍显示当前目标柱。
6. **兼容/自检**：
   - `SpectrumBands.values` 改为非 `@Published` 普通属性（仅主线程读写：分析回调在主线程写入，Canvas 在主线程读取）；新增 `@Published var isVisible: Bool = true`（由 `PlayerEngine.setUIVisible` 同步，仅遮挡变化时触发一次视图更新）。
   - `PlayerEngine.settleSpectrumForRender` 仍同步取 `bandsSync`；`checkSpectrum`、`checkSpectrumBlockReuse` 继续通过。
   - 新增 `checkSpectrumPhysics`：用固定步长驱动 `SpectrumMeterModel`，验证 attack 快速上升、release 慢速回落、峰值保持 0.7s 内不落、保持后加速下落、`dt` 钳制；自检 43 → 44 项（`spectrumphysics=`）。
7. README 更新频谱说明（60fps 渲染 + 时间型弹道 + 30Hz 分析）与自检项数。

## 非目标

- 不换 Metal / MTKView（方案 B 留作后续）；不改变 LED 分段视觉风格、颜色 ramp、列数、面板布局。
- 不更换音频播放管线（继续 AVAudioPlayer + 文件块解码 FFT），不引入音频设备采集。
- 不新增用户可调滑块（灵敏度/速度等）；不加新的音频特征（beat、wetness 等）。

## 反目标

- 不能让频谱重绘导致右侧面板/整窗 60 fps 重绘：只有 `SpectrumView` 内部的 TimelineView/Canvas 更新。
- 不能让静置或暂停时持续 60 fps 空转：TimelineView 必须按 `isPlaying/isVisible` 暂停。
- 不能降低 `checkSpectrum` 的频带准确性或破坏多碟/歌词等既有自检；离屏渲染（`--render-ui`）不能因 TimelineView 失败。
- 不能把平滑逻辑留两份（分析端旧平滑与视图新弹道叠加）；旧的按调用次数平滑必须移除。

## 方案（已选）

- A（用户选定）：60 fps 显示循环 + 时间型弹道 + Canvas 批量绘制；分析 ~30 Hz。
- B（不做）：MTKView + Metal 重写渲染。
- C（不做）：仅提高分析频率不做插值（仍会有台阶感）。

## 设计细节

- `Sources/MusicApp/SpectrumAnalyzer.swift`：`sampleBands(at:)` 改为解码/缓存后直接返回 `bandTargets()` 的拷贝（原始 0...1 目标）；移除 `smoothed` 状态与旧 attack/release；`prepare/reset` 不再重置 smoothed。`instants`/`centreFrequency`/`bandsSync` 签名不变。
- `Sources/MusicApp/TransportState.swift`：`SpectrumBands` 保留 `ObservableObject` 以兼容 `.environmentObject`；`var values: [CGFloat]`（非 `@Published`，主线程读写）；`@Published var isVisible: Bool = true`。
- `Sources/MusicApp/Player.swift`：
  - 新增 30 Hz 频谱定时器（`Timer(timeInterval: 1/30...)`，加入 `.common`），与 15 Hz 进度定时器分开；`startTimer()` 同时启动、`stopTimer()` 同时失效；`setUIVisible` 同步 `bands.isVisible`（主线程）。
  - `requestSpectrum()` 去掉 12 Hz 节流（由 30 Hz 定时器驱动），保留单请求在途与 `track.url != nil` 判断；回调写入 `self.spectrum = values`（即 `bands.values`）。
  - 窗口遮挡/暂停时频谱定时器随 `stopTimer`/`startTimer` 与 `uiIsVisible` 守卫停掉；模拟时钟曲目不请求分析。
- `Sources/MusicApp/Views/SpectrumView.swift`：
  - 新增同文件（或 `SpectrumMeterModel.swift`）的 `SpectrumMeterModel`：`levels`、`peaks`、`hold`、`fallSpeed`、`lastTime`；`advance(now: Date, targets: [CGFloat])`、参数常量（`attackTau=0.018`、`releaseTau=0.24`、`peakHold=0.7`、`peakFallAcceleration=1.1`、`maxStep=0.05`）、`reset()`；列数固定 `Spectrum.columns = 56`。
  - `SpectrumView`：`@EnvironmentObject private var bands: SpectrumBands`、`@EnvironmentObject private var cursor: PlaybackCursor`、`@StateObject private var meter = SpectrumMeterModel()`；`RenderMode.isOffscreen` 直接画静态 Canvas（目标 = `bands.values`，无峰值衰减动画）；否则 `TimelineView(.animation(paused: !cursor.isPlaying || !bands.isVisible))`，Canvas 内 `meter.advance(now: context.date, targets: bands.values)` 后批量按行绘制。
  - 绘制：每帧算 `cells = max(1, Int(height / cellPitch))` 与 `cellColors[cells]`；根据 `meter.levels/peaks` 求每列 `lit`/`peakCell`（保持现有 `min(1, value*1.06)` 与 `peak > value + 0.02` 条件）；按行 `Path` 批量填充，峰值格批量或逐列填充；颜色 ramp 与现有完全一致（`Spectrum.color(at:)` 可复用）。
- `Sources/MusicApp/SelfTest.swift`：新增 `checkSpectrumPhysics()` 并接入汇总 `spectrumphysics=`；自检项数 43 → 44。
- `README.md`：频谱描述与自检项数更新。

## 留给构建者

- `SpectrumMeterModel` 放 `SpectrumView.swift` 还是独立文件、常量命名、绘制里批量 Path 的具体写法；如 `TimelineView(.animation)` 在 `ImageRenderer` 之外有平台差异，以 macOS 14+ 编译通过为准。
