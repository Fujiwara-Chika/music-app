# 频谱 144Hz 丝滑优化 设计稿

日期：2026-12-15
状态：待批准

## 背景与实测

当前实现是 `SpectrumView` 用 SwiftUI `TimelineView(.animation)` + `Canvas`，每帧推进 `SpectrumMeterModel`。在用户的主显示器（1920×1080 @ 144Hz）上实测：

- `TimelineView(.animation)` 的 `Canvas` 更新约 **126 次/秒**（SwiftUI 动画调度上限，拿不到 144）。
- 原生 `NSView` + `CADisplayLink`（`preferredFrameRateRange` 设为 `NSScreen.maximumFramesPerSecond`）约 **144 次/秒**。

另外两处按格取整会削弱高刷新率下的顺滑感：

- 柱子高度：`Int((value * 1.06 * cells).rounded())`，整格跳变。
- 峰值帽：按整格索引取整，整格跳动。

## 目标

1. **真正跑满显示器刷新率**：运行期频谱改为 `NSViewRepresentable` 包裹的 `NSView` 子类，由 `CADisplayLink` 驱动（`displayLink(target:selector:)`，`preferredFrameRateRange` 最大值与首选值取 `screen.maximumFramesPerSecond`，`add(to: .main, forMode: .common)`），在 `draw(_:)` 里用 CoreGraphics 直接画，不再每帧触发 SwiftUI 视图求值。
2. **亚格平滑**（保留 LED 分段风格）：
   - 柱子：连续 `levelCells = min(1, value*1.06) * cells`；整数格照旧批量填充，多出的 `frac`（0...1）在下一格上用 `frac` 不透明度画一个部分亮格；静止/整格时观感不变。
   - 峰值帽：按连续位置 `y = height - peak * cells * cellPitch` 绘制，保持 1.25pt 小格高度，下落时逐帧滑动而不是整格跳。
3. **分析提到 60 Hz**：`PlayerEngine` 的频谱定时器从 30 Hz 改为 60 Hz（仍单请求在途、仅真实曲目且可见时运行）。弹道仍是时间型 `dt` 公式，60/120/144Hz 下观感一致。
4. **保持省电与暂停语义**：
   - 仅在 `cursor.isPlaying && bands.isVisible` 时启动 `CADisplayLink`；暂停/遮挡/离开窗口时 invalidate，停止时重置 `SpectrumMeterModel` 并重绘为全平。
   - `RenderMode.isOffscreen` 保留 SwiftUI `Canvas` 静态分支（`ImageRenderer` 不能绘制 AppKit 视图），离屏截图不崩溃。
5. **验证/文档**：
   - `swift build`、`--self-test` 44 项全 PASS（`SpectrumMeterModel` 常量与测试不变；可补一条几何/亚格纯函数测试如有需要）、`--render-ui` 正常。
   - 更新 `README.md` 频谱说明：分析约 60 Hz，显示跟随显示器刷新率（最高 144Hz），仍保留 `SpectrumView` 文件名与离屏渲染路径。

## 非目标

- 不引入 Metal / 第三方依赖；不乱改 LED 配色、列数、格距与面板布局。
- 不增加用户可调项（灵敏度/平滑速度等）。
- 不改音频播放管线与 FFT 算法。

## 反目标

- 不能让暂停/遮挡时 `CADisplayLink` 继续空转；不能泄漏 display link（view 移出窗口/deinit 要 invalidate）。
- 不能在 SwiftUI 主线程每帧重算整个面板；只有频谱 `NSView` 自己重绘。
- 不能破坏离屏渲染（`--render-ui`）与 44 项自检；不能改变暂停/停播归零行为。

## 方案

在现有方案 A（Canvas + 时间型弹道）基础上做两项升级：显示循环换成 `CADisplayLink` 驱动的 `NSView`（CoreGraphics 直接绘制），并给柱子/峰值帽加亚格平滑；分析从 30 Hz 提到 60 Hz。Metal 方案（B）仍然不做。

## 留给构建者

- `SpectrumDisplayView` 与 `SpectrumView` 的拆分（NSView 负责 display link + 绘制，SwiftUI 层只传 `bands`/`cursor` 状态与 offscreen 分支）。
- CoreGraphics 绘制细节（按行批量 path + 亚格部分格 + 连续峰值帽）、色调沿用现有 `Spectrum.color(at:)`。
