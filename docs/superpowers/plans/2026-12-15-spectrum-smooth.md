# 频谱丝滑显示 实施计划（方案 A）

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 频谱从「12 Hz 跳变重绘」改为「约 30 Hz 分析 + 60 fps 显示循环 + 时间型 attack/release/峰值弹道 + 批量 Canvas 绘制」，保留现有 LED 分段风格。

**Architecture:** `SpectrumAnalyzer` 只产出未平滑的原始频带目标；`PlayerEngine` 用独立 30 Hz 定时器把目标写入 `SpectrumBands.values`（主线程、非 `@Published`）；`SpectrumView` 用 `TimelineView(.animation)` 每帧让 `SpectrumMeterModel` 按 `dt` 推进弹道，并在 `Canvas` 中按行批量绘制 LED 小格；暂停/遮挡时 TimelineView 暂停，离屏渲染走静态分支。

**Tech Stack:** Swift 5.9 / macOS 14+、SwiftUI（`TimelineView` / `Canvas`）、Accelerate vDSP、现有 `--self-test` 无窗口自检（无 XCTest 目标）。

**Spec:** `docs/superpowers/specs/2026-12-15-spectrum-smooth-design.md`

## Global Constraints

- 保留 LED 视觉规格：56 列、柱宽 2.6pt、格高 1.25pt、格距 1.6pt、四段颜色 ramp、`min(1, value*1.06)` 的亮格计算、峰值格条件 `peak > value + 0.02` 与 0.55 透明度。
- 弹道常量：attack tau `0.018s`、release tau `0.24s`、峰值保持 `0.7s`、峰值下落加速度 `1.1 /s²`、`dt` 钳制 `0...0.05`；公式 `alpha = 1 - exp(-dt / tau)`。
- 分析频率约 30 Hz（独立定时器，单请求在途）；模拟时钟/无音频曲目不请求分析；窗口遮挡或暂停时不请求分析。
- `SpectrumBands.values` 不是 `@Published`（仅主线程读写）；`@Published var isVisible = true` 由 `PlayerEngine.setUIVisible` 同步。
- 只有 `SpectrumView` 内部 60 fps 更新；不得让 `NowPlayingPanel`/整窗订阅高频时钟。暂停（`!cursor.isPlaying`）或窗口遮挡时 `TimelineView` 必须 `paused`；`RenderMode.isOffscreen` 必须走无 `TimelineView` 的静态 Canvas 分支。
- 不引入 Metal/第三方依赖；不改 `SpectrumAnalyzer.instants` / `centreFrequency` / `bandsSync` 的函数签名，不改面板布局。
- 构建 `swift build` 期望 `Build complete!`；快速自检 `./.build/debug/MusicApp --self-test /tmp/no-such-music-folder` 输出 `selftest: PASS (...)`；离屏渲染 `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png` 输出 `rendered ...`。
- 代码注释英文、UI 文案中文，风格与现有文件一致。

## Review Focus

- 首帧/大步长：首次 `advance` 直接采用目标值不跳变；`dt` 超过 0.05s（卡顿/切后台回来）钳制到 0.05s，数值不越界、不产生负值（Task 1 测试覆盖）。
- 时间型弹道：attack 在 50ms 内快速上升，release 随 `dt` 慢回落；峰值在 0.7s 保持期内不动，之后加速下落且不低于当前柱高（Task 1 测试覆盖）。
- 只平滑一次：`SpectrumAnalyzer` 必须移除旧的按调用次数平滑，否则会与视图弹道叠加（Task 1 代码检查点 + `checkSpectrumBlockReuse` 仍通过）。
- 不空转：暂停/遮挡时 `TimelineView` 暂停；离屏渲染不依赖 `TimelineView`（Task 2 代码检查点 + 离屏渲染验证）。
- 绘制批量：按行批量 `Path` 填充（约 22 次）而不是逐格 `Path(roundedRect:)` 上千次；颜色 ramp 与峰值条件与旧版一致（Task 2 代码检查点）。

---

### Task 1: 分析端输出原始目标、`SpectrumMeterModel` 弹道与 30 Hz 采样

**Files:**
- Create: `Sources/MusicApp/SpectrumMeterModel.swift`
- Modify: `Sources/MusicApp/SpectrumAnalyzer.swift`
- Modify: `Sources/MusicApp/TransportState.swift`
- Modify: `Sources/MusicApp/Player.swift`
- Test: `Sources/MusicApp/SelfTest.swift`

**Interfaces:**
- Produces:
  - `@MainActor final class SpectrumMeterModel: ObservableObject`
    - `static let attackTau: TimeInterval = 0.018`, `releaseTau = 0.24`, `peakHold = 0.7`, `peakFallAcceleration: CGFloat = 1.1`, `maxStep = 0.05`
    - `init(columns: Int = SpectrumAnalyzer.bandCount)`
    - `private(set) var levels: [CGFloat]`, `peaks: [CGFloat]`
    - `func advance(now: Date, targets: [CGFloat])`
    - `func reset()`
  - `SpectrumBands.values: [CGFloat]`（普通属性）、`@Published var isVisible: Bool = true`
  - `SpectrumAnalyzer.bandsSync(at:)` / `bands(at:completion:)` 返回未平滑目标

- [ ] **Step 1: 写失败测试**

在 `SelfTest.swift` 新增（`wait` 之前）并接入 `runIfRequested()`：`let okSpectrumPhysics = checkSpectrumPhysics()`，加入 `ok` 链与汇总括号 `spectrumphysics=\(okSpectrumPhysics)`。

```swift
    private static func checkSpectrumPhysics() -> Bool {
        var ok = true
        func expect(_ cond: Bool, _ label: String) {
            if !cond { ok = false; print("selftest: spectrum-physics FAIL \(label)") }
        }
        let model = SpectrumMeterModel()
        let cols = SpectrumAnalyzer.bandCount
        var targets = [CGFloat](repeating: 0, count: cols)
        var now = Date(timeIntervalSinceReferenceDate: 1000)

        // 首帧直接采用目标
        targets[0] = 1
        model.advance(now: now, targets: targets)
        expect(abs(model.levels[0] - 1) < 0.001, "first frame adopts target")
        expect(abs(model.peaks[0] - 1) < 0.001, "first frame peak")

        // release：50ms 后仍在 0.75...0.95 之间
        targets[0] = 0
        now = now.addingTimeInterval(0.05)
        model.advance(now: now, targets: targets)
        let after50ms = model.levels[0]
        expect(after50ms > 0.75 && after50ms < 0.95, "release 50ms got \(after50ms)")
        expect(abs(model.peaks[0] - 1) < 0.001, "peak holds at top")

        // 以 60fps 再走 45 帧（共约 0.8s），峰值应已开始下落但仍高于柱高
        for _ in 0..<45 {
            now = now.addingTimeInterval(1.0 / 60.0)
            model.advance(now: now, targets: targets)
        }
        expect(model.peaks[0] < 0.999 && model.peaks[0] > model.levels[0], "peak falls after hold")

        // dt 钳制：10s 跳跃等同于 0.05s 一步，结果保持有效
        now = now.addingTimeInterval(10)
        model.advance(now: now, targets: targets)
        expect(model.levels[0] >= 0 && model.levels[0] < 0.2, "clamped large step decays")
        expect(model.peaks[0] >= model.levels[0], "peak never below level")

        // attack：从 0 开始 50ms 后快速上升
        model.reset()
        var t = Date(timeIntervalSinceReferenceDate: 2000)
        model.advance(now: t, targets: targets)   // targets[0] == 0
        targets[0] = 1
        t = t.addingTimeInterval(0.05)
        model.advance(now: t, targets: targets)
        expect(model.levels[0] > 0.85, "attack fast within 50ms got \(model.levels[0])")
        return ok
    }
```

- [ ] **Step 2: 运行确认失败**

Run: `swift build 2>&1 | tail -12`
Expected: 编译失败，`cannot find 'SpectrumMeterModel' in scope`。

- [ ] **Step 3: 实现 `SpectrumMeterModel.swift`**

```swift
import Foundation
import SwiftUI

/// Per-frame display ballistics for the LED meter. Analysis produces raw
/// targets at ~30 Hz; the view calls `advance` every display refresh (~60 fps)
/// with the elapsed time so attack/release and peak-hold motion are time-based
/// and independent of the analysis cadence.
@MainActor
final class SpectrumMeterModel: ObservableObject {
    static let attackTau: TimeInterval = 0.018
    static let releaseTau: TimeInterval = 0.24
    static let peakHold: TimeInterval = 0.7
    static let peakFallAcceleration: CGFloat = 1.1
    static let maxStep: TimeInterval = 0.05

    private(set) var levels: [CGFloat]
    private(set) var peaks: [CGFloat]
    private var hold: [TimeInterval]
    private var fallSpeed: [CGFloat]
    private var lastTime: Date?
    private let columns: Int

    init(columns: Int = SpectrumAnalyzer.bandCount) {
        self.columns = columns
        levels = Array(repeating: 0, count: columns)
        peaks = Array(repeating: 0, count: columns)
        hold = Array(repeating: 0, count: columns)
        fallSpeed = Array(repeating: 0, count: columns)
    }

    func reset() {
        levels = Array(repeating: 0, count: columns)
        peaks = Array(repeating: 0, count: columns)
        hold = Array(repeating: 0, count: columns)
        fallSpeed = Array(repeating: 0, count: columns)
        lastTime = nil
    }

    func advance(now: Date, targets: [CGFloat]) {
        guard let last = lastTime else {
            // First frame adopts the current targets so the meter does not
            // sweep up from zero when it appears.
            lastTime = now
            for index in 0..<columns {
                let target = index < targets.count ? min(1, max(0, targets[index])) : 0
                levels[index] = target
                peaks[index] = target
                hold[index] = Self.peakHold
                fallSpeed[index] = 0
            }
            return
        }
        lastTime = now
        let dt = min(max(now.timeIntervalSince(last), 0), Self.maxStep)
        guard dt > 0 else { return }
        step(dt: dt, targets: targets)
    }

    private func step(dt: TimeInterval, targets: [CGFloat]) {
        let attack = CGFloat(1 - exp(-dt / Self.attackTau))
        let release = CGFloat(1 - exp(-dt / Self.releaseTau))
        for index in 0..<columns {
            let target = index < targets.count ? min(1, max(0, targets[index])) : 0
            let current = levels[index]
            levels[index] = current + (target - current) * (target > current ? attack : release)
            if levels[index] >= peaks[index] {
                peaks[index] = levels[index]
                hold[index] = Self.peakHold
                fallSpeed[index] = 0
            } else if hold[index] > 0 {
                hold[index] = max(0, hold[index] - dt)
            } else {
                fallSpeed[index] += Self.peakFallAcceleration * CGFloat(dt)
                peaks[index] = max(levels[index], peaks[index] - fallSpeed[index] * CGFloat(dt))
            }
        }
    }
}
```

- [ ] **Step 4: 改 `SpectrumAnalyzer.swift` 输出原始目标**

- 删除 `smoothed` 属性及 `prepare`/`reset` 中对 `smoothed` 的重置。
- `sampleBands(at:)` 末尾删除旧 attack/release 平滑循环，改为 `return Array(bandTargets())`（返回拷贝，避免调用方共享 `bandTargetsScratch` 的缓冲）。
- 更新 `sampleBands` 上方注释：分析只输出原始目标频带，平滑由视图的 `SpectrumMeterModel` 在 60 fps 显示循环里负责。

- [ ] **Step 5: 改 `TransportState.swift` 与 `Player.swift`**

`TransportState.swift` 的 `SpectrumBands`：

```swift
/// Latest raw spectrum targets written by the player on the main thread and
/// pulled every display frame by `SpectrumView`. `values` is deliberately not
/// `@Published`: the 60 fps `TimelineView` already redraws the canvas, and
/// publishing at 30 Hz would invalidate SwiftUI observers for nothing.
@MainActor
final class SpectrumBands: ObservableObject {
    var values: [CGFloat] = Array(repeating: 0, count: SpectrumAnalyzer.bandCount)
    /// Paused when the window is occluded/minimised.
    @Published var isVisible: Bool = true
}
```

`Player.swift`：

- 删除 `private var lastAnalysisAt = Date.distantPast`。
- 新增 `private var spectrumTimer: Timer?`。
- `startTimer()` 在创建进度定时器后增加 30 Hz 频谱定时器：

```swift
        let s = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.spectrumTick() }
        }
        RunLoop.main.add(s, forMode: .common)
        spectrumTimer = s
```

- `stopTimer()` 里同时 `spectrumTimer?.invalidate(); spectrumTimer = nil`。
- `tick()` 的 `if let player` 分支删除 `requestSpectrum()` 调用（交给独立频谱定时器）。
- 新增：

```swift
    private func spectrumTick() {
        guard isPlaying, uiIsVisible, let track = currentTrack, track.url != nil else { return }
        requestSpectrum()
    }
```

- `requestSpectrum()` 删除开头 12 Hz 节流两行（`guard Date()...` 与 `lastAnalysisAt = Date()`），保留 `guard !isAnalysisInFlight, let track = currentTrack, track.url != nil else { return }` 与其余逻辑；更新注释说明由 30 Hz 定时器驱动、单请求在途。
- `setUIVisible(_:)` 在设置 `uiIsVisible` 后同步 `bands.isVisible = visible`。

- [ ] **Step 6: 运行测试确认通过**

Run: `swift build 2>&1 | tail -5 && ./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)|spectrum"`
Expected: `Build complete!`；`selftest: PASS (... spectrumphysics=true ...)`，且 `spectrum block reuse — bands=[22,22,…] stable=true` 仍打印并通过。

- [ ] **Step 7: 提交**

```bash
git add Sources/MusicApp/SpectrumMeterModel.swift Sources/MusicApp/SpectrumAnalyzer.swift Sources/MusicApp/TransportState.swift Sources/MusicApp/Player.swift Sources/MusicApp/SelfTest.swift
git commit -m "频谱：分析输出原始目标，30Hz 采样，时间型弹道模型"
```

---

### Task 2: `SpectrumView` 60 fps 显示循环、批量绘制与 README

**Files:**
- Modify: `Sources/MusicApp/Views/SpectrumView.swift`
- Modify: `README.md`

**Interfaces:**
- Consumes: `SpectrumMeterModel`（Task 1）、`SpectrumBands.values` / `isVisible`（Task 1）、`PlaybackCursor.isPlaying`（现有）。
- Produces: 无对外新接口；`SpectrumView` 内部改用 `TimelineView(.animation)` + 批量 Canvas。

- [ ] **Step 1: 重写 `SpectrumView.swift`**

结构固定为：

```swift
import SwiftUI

/// The 56-bar LED spectrum strip along the bottom of the now-playing panel.
struct SpectrumView: View {
    @EnvironmentObject private var bands: SpectrumBands
    @EnvironmentObject private var cursor: PlaybackCursor
    @StateObject private var meter = SpectrumMeterModel()

    private var paused: Bool { !cursor.isPlaying || !bands.isVisible }

    var body: some View {
        if RenderMode.isOffscreen {
            Canvas { context, size in
                let levels = Self.clamped(bands.values)
                Self.draw(context: &context, size: size, levels: levels,
                          peaks: Array(repeating: 0, count: Spectrum.columns))
            }
        } else {
            TimelineView(.animation(minimumInterval: nil, paused: paused)) { timeline in
                Canvas { context, size in
                    meter.advance(now: timeline.date, targets: bands.values)
                    Self.draw(context: &context, size: size,
                              levels: meter.levels, peaks: meter.peaks)
                }
            }
        }
    }
}
```

- 保留原 `Spectrum` 常量（columns=56、barWidth=2.6、cellHeight=1.25、cellPitch=1.6、ramp、`color(at:)`）；删除旧的 `peakDecay` 与 `@State peaks` / `.onChange`。
- `static func clamped(_ values: [CGFloat]) -> [CGFloat]`：返回长度 56、每个值钳制到 `0...1` 的数组。
- `static func draw(context: inout GraphicsContext, size: CGSize, levels: [CGFloat], peaks: [CGFloat])`：
  - `guard height > 4, width > 4`；`pitch = width / 56`；`cells = max(1, Int(height / cellPitch))`。
  - 预先按 `cells` 计算 `cellColors[cell] = Spectrum.color(at: (cell + 0.5) / cells)`（每帧约 22 个 Color）。
  - 每列计算 `lit = 0...cells`（由 `min(1, value * 1.06)` 与 `value = clamped` 决定）和 `peakCell`（仅当 `peak > value + 0.02` 时 `min(cells - 1, rounded(peak * cells))`，否则 -1）。
  - 逐行绘制：对 `cell in 0..<cells` 建一个 `Path`，把该行所有亮的列用 `path.addRoundedRect(in: CGRect(x: column * pitch + (pitch - barWidth)/2, y: height - (cell + 1) * cellPitch, width: barWidth, height: cellHeight), cornerSize: CGSize(width: 0.35, height: 0.35))` 加入，`context.fill(path, with: .color(cellColors[cell]))`；同一行再建峰值 `Path`（`peakCell == cell` 的列），用 `cellColors[cell].opacity(0.55)` 填充。空 Path 跳过。

- [ ] **Step 2: 更新 `README.md`**

- 功能表「工程」行与「无窗口自检」段落：`43 项` → `44 项`。
- 「右下角的 LED 频谱」小节：改为描述「约 30 Hz 分析 + 60 fps 显示循环（`TimelineView(.animation)`）+ 时间型 attack/release 与峰值保持 0.7s 后加速下落；周期内按行批量绘制 LED 格子；暂停/遮挡时停止刷新」；保留 440 Hz / 6 kHz 落点、示例库静止、`spectrum-live.png` 说明。
- 性能小节（「## 播放时的 CPU」）：更新为当前做法说明——分析 30 Hz 原始目标快照、显示 60 fps 时间型平滑，静置/暂停/遮挡不重绘；旧的 12 Hz 历史说明可保留但注明已被 60 fps 显示循环取代，避免与现状矛盾（不要编造新的 CPU 百分比数字；沿用已有测量方法说明）。

- [ ] **Step 3: 构建、自检与离屏渲染验证**

Run: `swift build 2>&1 | tail -5`
Expected: `Build complete!`。

Run: `./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)|spectrum"`
Expected: `selftest: PASS (... spectrumphysics=true ...)`，无 FAIL。

Run: `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png 2>&1 | tail -3; ls -l /tmp/lyrics-ui.png`
Expected: `rendered /tmp/lyrics-ui.png`，文件存在非空，无 `TimelineView` 相关崩溃（离屏走静态分支）。

- [ ] **Step 4: 提交**

```bash
git add Sources/MusicApp/Views/SpectrumView.swift README.md
git commit -m "频谱视图：60fps TimelineView、批量 LED 绘制与静态离屏分支"
```
