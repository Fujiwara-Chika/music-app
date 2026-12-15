# 歌词字号调整 实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在顶栏「⋯」外观弹窗增加「歌词字号」滑块（8–20 pt，默认 10.5 pt），歌词区所有文字按该基准字号实时缩放并持久化。

**Architecture:** `AppearanceSettings` 新增 `lyricsFontSize`（含钳制、持久化、`--lyrics-font-size` 启动覆盖与可注入 `UserDefaults`/参数数组以便自检）；`LyricsView`（含 `SyncedLyricsBody`）读取该值并统一用 `Typo.face(fontSize)`，当前行 +1 pt semibold；`TopBar.AppearancePanel` 加一行滑块；自检新增 `checkAppearanceLyricsFont`，README 同步更新。

**Tech Stack:** Swift 5.9 / macOS 14+、SwiftUI、`UserDefaults`、现有 `--self-test` 无窗口自检（无 XCTest 目标）。

**Spec:** `docs/superpowers/specs/2026-12-15-lyrics-font-size-design.md`

## Global Constraints

- 只调歌词字号：不改表格/侧栏/底栏/右面板其他文字字号、行高、列宽、`Metrics` 常量。
- 范围 `8...20` pt，默认 `10.5` pt；读回与赋值均钳制到范围。
- 持久化 key：`appearance.lyricsFontSize`；启动覆盖 `--lyrics-font-size <pt>` 只作用于本次启动，不写回 `UserDefaults`。
- `AppearanceSettings` 现有 `--opacity` / `--blur` / `--column-widths` 行为不变；`init(defaults: UserDefaults = .standard)` 保持 `AppearanceSettings()` 无参调用兼容。
- 自检不得触碰用户真实 `UserDefaults`（用一次性 suite 并在结束时清理）。
- 不让 `NowPlayingPanel` 订阅 `ProgressClock`；不改歌词获取/缓存逻辑。
- 构建 `swift build` 期望 `Build complete!`；快速自检 `./.build/debug/MusicApp --self-test /tmp/no-such-music-folder` 输出 `selftest: PASS (...)`；离屏渲染 `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png` 输出 `rendered ...`。
- 代码注释英文、UI 文案中文，风格与现有文件一致。

## Review Focus

- 赋值超出范围（如 30 / 2）后读取与持久化的值必须被钳制，不得把越界值写进 `UserDefaults`（Task 1 测试覆盖高/低边界与往返）。
- 启动覆盖设置后，同进程新构造的 `AppearanceSettings` 不得读到覆盖值（未被写盘）（Task 1 测试覆盖）。
- 无歌词/加载中状态文案、作词作曲、静态歌词、同步歌词普通行/当前行在放大后都跟随基准字号且层级保留（Task 2 代码检查点，离屏渲染验证不崩溃）。
- `AppearanceSettings()` 无参构造在 `RootView` / 渲染工具等现有调用点保持可用（Task 1 编译覆盖）。
- 外观弹窗新增滑块不破坏原有控件与弹窗宽度（Task 2 渲染/构建检查）。

---

### Task 1: `AppearanceSettings` 歌词字号状态、启动覆盖与自检

**Files:**
- Modify: `Sources/MusicApp/AppearanceSettings.swift`
- Test: `Sources/MusicApp/SelfTest.swift`（新增 `checkAppearanceLyricsFont`，接入汇总）

**Interfaces:**
- Produces:
  - `AppearanceSettings.lyricsFontRange: ClosedRange<Double>`（`8...20`）
  - `AppearanceSettings.defaultLyricsFontSize: Double`（`10.5`）
  - `AppearanceSettings.lyricsFontSize: Double`（`@Published`，钳制并持久化到 key `appearance.lyricsFontSize`）
  - `init(defaults: UserDefaults = .standard)`
  - `applyLaunchOverrides(arguments: [String] = CommandLine.arguments)`（新增 `--lyrics-font-size <pt>`，不落盘）

- [ ] **Step 1: 写失败测试**

在 `SelfTest.swift` 增加（放在末尾 `wait` 之前即可）：

```swift
private static func checkAppearanceLyricsFont() -> Bool {
    var ok = true
    func expect(_ cond: Bool, _ label: String) {
        if !cond { ok = false; print("selftest: lyricsfont FAIL \(label)") }
    }
    let suiteName = "local.aria.music.selftest.font.\(UUID().uuidString)"
    guard let suite = UserDefaults(suiteName: suiteName) else {
        print("selftest: lyricsfont FAIL no suite")
        return false
    }
    defer { suite.removePersistentDomain(forName: suiteName) }
    let settings = AppearanceSettings(defaults: suite)
    expect(abs(settings.lyricsFontSize - 10.5) < 0.001, "default 10.5")
    settings.lyricsFontSize = 30
    expect(abs(settings.lyricsFontSize - 20) < 0.001, "clamp high 20")
    settings.lyricsFontSize = 2
    expect(abs(settings.lyricsFontSize - 8) < 0.001, "clamp low 8")
    settings.lyricsFontSize = 15
    let reloaded = AppearanceSettings(defaults: suite)
    expect(abs(reloaded.lyricsFontSize - 15) < 0.001, "persisted 15")

    let overrideName = "local.aria.music.selftest.font.override.\(UUID().uuidString)"
    guard let overrideSuite = UserDefaults(suiteName: overrideName) else {
        print("selftest: lyricsfont FAIL no override suite")
        return false
    }
    defer { overrideSuite.removePersistentDomain(forName: overrideName) }
    let overridden = AppearanceSettings(defaults: overrideSuite)
    overridden.applyLaunchOverrides(arguments: ["Music", "--lyrics-font-size", "18"])
    expect(abs(overridden.lyricsFontSize - 18) < 0.001, "launch override 18")
    expect(abs(AppearanceSettings(defaults: overrideSuite).lyricsFontSize - 10.5) < 0.001,
           "override not persisted")
    return ok
}
```

在 `runIfRequested()` 加 `let okLyricsFont = checkAppearanceLyricsFont()`，加入 `ok` 链与汇总括号 `lyricsfont=\(okLyricsFont)`。

- [ ] **Step 2: 运行确认失败**

Run: `swift build 2>&1 | tail -15`
Expected: 编译失败（`extra argument 'defaults' in call` / `cannot find 'lyricsFontSize' in scope` / `extra argument 'arguments' in call`）。

- [ ] **Step 3: 实现 `AppearanceSettings` 改动**

- `Key` 增加 `static let lyricsFontSize = "appearance.lyricsFontSize"`。
- 类常量：`static let lyricsFontRange: ClosedRange<Double> = 8...20`、`static let defaultLyricsFontSize: Double = 10.5`。
- 把 `private let defaults = UserDefaults.standard` 改成 `private let defaults: UserDefaults`。
- 新增属性：

```swift
@Published var lyricsFontSize: Double {
    didSet {
        let clamped = Self.clamp(lyricsFontSize, to: Self.lyricsFontRange)
        if clamped != lyricsFontSize { lyricsFontSize = clamped; return }
        guard !isApplyingOverride else { return }
        defaults.set(lyricsFontSize, forKey: Key.lyricsFontSize)
    }
}
```

- `init(defaults: UserDefaults = .standard)`：`self.defaults = defaults`；原有四项初始化保持不变；增加
  `lyricsFontSize = Self.clamp(defaults.object(forKey: Key.lyricsFontSize) as? Double ?? Self.defaultLyricsFontSize, to: Self.lyricsFontRange)`。
- `applyLaunchOverrides(arguments: [String] = CommandLine.arguments)`：函数体里 `let arguments = CommandLine.arguments` 改为使用参数；在 `--blur` 之后增加：

```swift
if let index = arguments.firstIndex(of: "--lyrics-font-size"), index + 1 < arguments.count,
   let value = Double(arguments[index + 1]) {
    lyricsFontSize = Self.clamp(value, to: Self.lyricsFontRange)
}
```

- [ ] **Step 4: 运行测试确认通过**

Run: `swift build 2>&1 | tail -5 && ./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)|lyricsfont"`
Expected: `Build complete!`；`selftest: PASS (... lyricsfont=true ...)`，无 `lyricsfont FAIL`。

- [ ] **Step 5: 提交**

```bash
git add Sources/MusicApp/AppearanceSettings.swift Sources/MusicApp/SelfTest.swift
git commit -m "外观设置：歌词字号（8–20pt）状态、启动覆盖与自检"
```

---

### Task 2: 外观弹窗滑块、歌词视图动态字号与 README

**Files:**
- Modify: `Sources/MusicApp/Views/TopBar.swift`（`AppearancePanel` 增加「歌词字号」滑块）
- Modify: `Sources/MusicApp/Views/LyricsView.swift`（读取 `AppearanceSettings.lyricsFontSize` 并应用到全部歌词文字）
- Modify: `README.md`（功能表/歌词小节/外观弹窗说明/自检 41 → 42）

**Interfaces:**
- Consumes: `AppearanceSettings.lyricsFontSize` / `lyricsFontRange`（Task 1）、`Typo.face(_:_:)`（现有）。

- [ ] **Step 1: 改 `LyricsView.swift`**

- `LyricsView` 增加 `@EnvironmentObject private var appearance: AppearanceSettings` 与
  `private var lyricsFontSize: CGFloat { CGFloat(appearance.lyricsFontSize) }`。
- 作词、作曲两个 `Text`：`.font(Typo.lyrics)` → `.font(Typo.face(lyricsFontSize))`。
- 无时间轴静态歌词 `Text(...)`：`.font(Typo.lyrics)` → `.font(Typo.face(lyricsFontSize))`。
- `statusText(_:)`：`.font(Typo.lyrics)` → `.font(Typo.face(lyricsFontSize))`。
- 同步模式调用：`SyncedLyricsBody(document: doc, fontSize: lyricsFontSize) { player.seek(to: $0) }`。
- `SyncedLyricsBody` 增加 `let fontSize: CGFloat`；`lineText` 中
  `.font(current ? Typo.face(fontSize + 1, .semibold) : Typo.face(fontSize))`。
  （`offscreen` 与 `scrolled` 都通过 `lineText`，自动一致。）
- 保持 `SyncedLyricsBody` 约 15Hz 时钟隔离与 `guard idx != currentIndex` 不变；行距/间距（8/10/`padding(.vertical, 90)`）不变。

- [ ] **Step 2: 改 `TopBar.swift` 的 `AppearancePanel`**

在「背景透明度」滑块之后、「背景显示专辑封面」开关之前加入：

```swift
sliderRow(
    "歌词字号",
    value: $appearance.lyricsFontSize,
    range: AppearanceSettings.lyricsFontRange,
    readout: String(format: "%.1f pt", appearance.lyricsFontSize)
)
```

- [ ] **Step 3: 更新 `README.md`**

- 功能表「显示」行（约 21 行）：在背景滑块后补「歌词字号滑块（8–20pt）」。
- 功能表「工程」行（约 24 行）与自检说明（约 83 行）：`41 项` → `42 项`。
- 「歌词」小节（约 87–95 行）增加一条：`- **字号**：顶栏「⋯」→「歌词字号」滑块（8–20 pt，默认 10.5 pt，当前行 +1 pt semibold），实时生效并记住设置；`--lyrics-font-size` 启动参数仅作用于本次启动。`
- 「顶栏都做什么」表「⋯」行（约 106 行）：`背景模糊 / 背景透明度滑块` 改为 `背景模糊 / 背景透明度 / 歌词字号滑块`。

- [ ] **Step 4: 构建、自检与离屏渲染验证**

Run: `swift build 2>&1 | tail -5`
Expected: `Build complete!`（无错误；无新增警告）。

Run: `./.build/debug/MusicApp --self-test /tmp/no-such-music-folder 2>&1 | grep -E "selftest: (PASS|FAIL)"`
Expected: `selftest: PASS (... lyricsfont=true ...)`，原有检查全部 true。

Run: `MUSIC_CACHE_DIR=$(mktemp -d) ./.build/debug/MusicApp --render-ui /tmp/lyrics-ui.png 2>&1 | tail -3; ls -l /tmp/lyrics-ui.png`
Expected: `rendered /tmp/lyrics-ui.png`，文件存在非空，无环境对象缺失崩溃（`LyricsView` 新依赖的 `AppearanceSettings` 在 `RootView` 内已注入，`IconPreview.renderUI` 走 `RootView` 自带的环境）。

- [ ] **Step 5: 提交**

```bash
git add Sources/MusicApp/Views/TopBar.swift Sources/MusicApp/Views/LyricsView.swift README.md
git commit -m "歌词字号：外观弹窗滑块、歌词区动态字号与 README"
```
