# 频谱 144Hz 与后台 CPU 优化 设计稿

日期：2026-12-15
状态：待批准

## 背景与实测

用户主显示器为 1920×1080 @ 144Hz，当前 2.36 构建（`TimelineView(.animation)` + SwiftUI `Canvas`）实测：

- 前台播放真实曲目：**约 22–31% CPU**；`sample` 显示主线程大量时间在 `CA::Transaction::commit → RenderBox` 里反复把圆角 LED 小格 `Path` 转成图形。
- 切到别的 App 但窗口仍可见（App 失焦）：**约 21% CPU**，因为动画循环只听窗口遮挡，没听 App 活跃状态。
- 完全隐藏：约 0.7–0.8% CPU（只剩音频播放管线），说明遮挡暂停有效。
- `TimelineView(.animation)` 在这块 144Hz 屏上实测约 **126 次/秒**；原生 `NSView` + `CADisplayLink`（`preferredFrameRateRange` 取屏幕最大刷新率）实测约 **144 次/秒**。
- 柱子/峰值按整数 LED 格取整，高刷下仍有台阶感。

## 目标

1. **跑满显示器刷新率**：运行期频谱改为 `NSViewRepresentable` 包裹的 `NSView` 子类，由 `CADisplayLink` 驱动（`displayLink(target:selector:)`，`preferredFrameRateRange` 最大值与首选值取 `screen.maximumFramesPerSecond`，`add(to: .main, forMode: .common)`），在 `draw(_:)` 里用 CoreGraphics 直接绘制，不再每帧触发 SwiftUI 视图求值/事务。
2. **大幅降低绘制开销**：运行期 LED 小格改用纯矩形（去掉 0.35pt 圆角，2x 屏上仅 0.7px，观感几乎无差），按行批量建 `CGMutablePath` 填充；不再经过 RenderBox 的圆角路径 Flattener。离屏 Canvas 静态分支同步用矩形保持观感一致。
3. **亚格平滑**（保留 LED 分段风格）：
   - 柱子：连续 `levelCells = min(1, value*1.06) * cells`；整数格照旧批量填充，多出的 `frac`（0...1）在下一格用 `frac` 不透明度画一个部分亮格。
   - 峰值帽：按连续位置 `y = height - peak * cells * cellPitch` 绘制，保持 1.25pt 格高，下落时逐帧滑动。
4. **后台 CPU 优化**：
   - App 失焦（`NSApplication.didResignActiveNotification`）或重新激活（`didBecomeActiveNotification`）时更新 `PlayerEngine.appIsActive`；仅在 `isPlaying && uiIsVisible && appIsActive` 时运行 30/60Hz 频谱分析与 `CADisplayLink`，否则暂停/停止；失焦但窗口可见时也暂停频谱动画（后台省电优先）。
   - `tick()` 在 `uiIsVisible && appIsActive` 不成立时跳过进度/UI 发布（仍每 3 秒持久化播放位置、模拟时钟继续推进并在末尾切歌、真实曲目靠 `AVAudioPlayerDelegate` 切歌）。
   - 停播/暂停时停止 display link 并重置弹道，重绘为全平；窗口遮挡/移出窗口/deinit 时 invalidate display link。
5. **分析提到 60 Hz**：`PlayerEngine` 频谱定时器从 30 Hz 改为 60 Hz（仍单请求在途、仅真实曲目且前台可见时运行）。弹道仍是时间型 `dt` 公式，60/120/144Hz 下观感一致。
6. **验证/文档**：
   - `swift build`、`--self-test` 44 项全 PASS（可把亚格几何断言并入现有 `spectrumphysics`）、`--render-ui` 正常。
   - 用真实音频文件实测并记录：前台可见播放 CPU 明显低于当前 20%+；失焦且窗口可见约等于隐藏/后台基线（音频管线，约 1–2%）；暂停/静置 0%。
   - 更新 `README.md` 频谱与性能说明（跟随显示器刷新率最高 144Hz、分析约 60Hz、后台暂停）。

## 非目标

- 不引入第三方依赖；运行时渲染在实现阶段按 CPU 实测改为 Metal（用户确认，见台账 ruling）；离屏渲染仍用 SwiftUI Canvas；不改 LED 配色、列数、格距、面板布局。
- 不增加用户可调项（灵敏度/平滑速度等）。
- 不改音频播放管线与 FFT 算法。

## 反目标

- 不能让 App 失焦、暂停、遮挡或最小化时 `CADisplayLink`/频谱定时器继续空转；不能泄漏 display link。
- 不能在 SwiftUI 主线程每帧重算面板；不能保留 RenderBox 圆角路径的重绘热点。
- 不能破坏离屏渲染（`--render-ui`）与 44 项自检；不能改变暂停/停播归零行为。

## 方案

在现有方案 A（时间型弹道）基础上：显示循环换成 `CADisplayLink` 驱动的 `NSView` + CoreGraphics 纯矩形批量绘制；柱子/峰值加亚格平滑；分析 60 Hz；按窗口可见与 App 活跃两级门控，失焦即停动画与分析。Metal 方案（B）仍不做。

## 留给构建者

- `SpectrumDisplayView`/`SpectrumView` 拆分（NSView 负责 display link + 绘制；SwiftUI 层只传 `bands`/`cursor` 状态与 offscreen 分支）。
- CoreGraphics 绘制细节（按行批量 `CGMutablePath` + 亚格部分格 + 连续峰值帽）、共享几何/配色常量。
- `AppActive` 通知在 `RootView` 接线，`PlayerEngine` 统一管理 `canRunSpectrum` 条件与定时器启停。
