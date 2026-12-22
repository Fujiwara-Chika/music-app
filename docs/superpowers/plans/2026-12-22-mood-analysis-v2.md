# 心情分析算法 v2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** 重写离线心情分析使调式/根音/响度更可靠，八个频道分布合理，并让旧快照自动重算。

**Architecture:** 在 `MoodAnalyzer` 内逐窗口提取归一化对数频谱通量、三角插值 chroma、大小三和弦投票和 dBFS 能量；跨窗口合并后再估 key/valence；`MoodFeatures` 增加可选算法版本；`LibraryStore` 后台重算过期项。

**Tech Stack:** Swift, AVFoundation, Accelerate/vDSP, ImageIO(无), SwiftUI 现有频道视图。

**Spec:** `docs/superpowers/specs/2026-12-22-mood-analysis-v2-design.md`

## Global Constraints
- 离线本地分析，不引入第三方依赖或网络。
- 不改曲库快照 JSON 语义：新增字段必须可选、旧快照可解码。
- 现有自检保持通过并可验证 120 BPM、大小三和弦、调式迁移。

## Review Focus
- 短曲/静音/单声道/无鼓点曲目不能崩溃或产出 NaN。
- 旧快照缺 `version` 时自动后台重算，不要求用户手动重扫。
- 相对大小调与 I–IV–V–I 不能把属和弦误判为主调。

---

### Task 1: MoodFeatures 特征与频道规则

**Files:** Modify `Sources/MusicApp/MoodFeatures.swift`, Test: `Sources/MusicApp/SelfTest.swift`

- [x] 加 `version: Int?`；`valencePosition = clamp(valence/0.48, -1, 1)`。
- [x] 频道改为基于 tempo/valence/energy 的规则分类，锚点用于 UI 标签位置。
- [x] 自检断言 150 BPM/valence 0.6/energy 0.8 → 欢快。

### Task 2: MoodAnalyzer v2

**Files:** Modify `Sources/MusicApp/MoodAnalyzer.swift`

- [x] 窗口特征：RMS 归一化、dBFS energy、对数 flux（≤8k）、55–2100 Hz 三角插值 chroma、逐帧大小三和弦投票与 root 直方图、频谱质心。
- [x] 跨窗口合并 chroma/root/chordBalance 后再 `estimateKey`，模式证据与根音约束；valence 亮度相对 0.62 归一。
- [x] `version = 2` 写入结果。

### Task 3: 缓存迁移与自检

**Files:** Modify `Sources/MusicApp/Library.swift`, `Sources/MusicApp/SelfTest.swift`

- [x] `LibraryStore.needsMoodAnalysis` 判断 `version ?? 1 < MoodAnalyzer.version`，用于 apply/analyseMissingMood/enrichMood。
- [x] 自检夹具增加 C–F–G–C 进行，验证根音 C 与版本迁移判定；全量自检 PASS。

### Task 4: 全库验证与交付

- [x] 5995 首真实曲库实跑：valence p05/p95 ≈ -0.31/+0.32，频道 8%–22%。
- [x] 构建 `Nocturne.app` + `Nocturne-2.43.dmg`，启动后台重算并保存快照。
- [x] 提交、推送、PR、合并、同步 main。
