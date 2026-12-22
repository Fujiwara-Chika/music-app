# Nocturne

macOS 极简音乐播放器，UI 参考 foobar2000 + foobox 皮肤。纯 SwiftUI + AVFoundation，无第三方依赖。Nocturne 原名「音乐」；bundle id `local.aria.music` 与缓存目录保持不变。

![实际运行截图（播放中，右下角是真实频谱）](Assets/shot-playing.png)
![导入真实音乐库](Assets/shot-real-playing.png)

## 功能

- **资料库**：`⌘O` 导入文件夹，递归扫描并读取标签与内嵌封面；扫描结果和封面落盘缓存，按 mtime + 文件大小增量重扫（5,806 首实测首次 4.2 秒，`⌘R` 0.3 秒）。
- **浏览**：播放列表 / 艺术家 / 专辑 / 流派 / 心情 / 播放统计视图；过滤框实时筛选（忽略大小写与变音符，支持简体/繁体、拼音全拼与首字母、日文平假名与罗马音；单个 CJK 字或 1–2 个拉丁字母仍走普通子串）；列头三态排序；主表格用 AppKit `NSTableView` 复用单元格。
- **排序**：默认按 专辑艺术家 → 年代降序（未知年份排最后）→ 专辑名，专辑内按 Disc → Track；点 `#` 列摊平同一顺序。切歌时选中行跟随正在播放，并按「跟随播放滚动」开关滚动到它。
- **播放**：播放/暂停、上一首/下一首、停止、拖动进度、顺序/列表循环/单曲循环/随机；退出恢复曲目与播放位置；音量与播放模式持久化。
- **播放列表**：新建/删除、右键添加曲目、表格过滤到列表；支持星级评分与勾选。
- **歌词**：显示在右侧面板频谱上方；来源按 手动记录 → 示例曲目 → 同名 `.lrc` → 内嵌标签 → 在线搜索（网易云 / 酷狗 / LRCLIB）并缓存；日文假名曲目优先酷狗，其余优先网易云，逐个源回退；在线匹配按 歌手 → 专辑 → Title 优先级评分（容忍 Single/专辑差异、简体/繁体与 featured 艺人写法），首个查询无结果时依次用专辑和纯标题回退；Title 含 `Instrumental` 不匹配歌词；带时间轴时逐行高亮滚动、点击行跳转；菜单「歌词 → 搜索歌词…」（`⇧⌘L`）同时搜索全部在线源并标注来源，手动换词；歌词字号 8 到 20pt、上下留白与边缘渐隐。
- **外观**：配色跟随当前曲目封面；背景模糊/透明度、背景封面开关、频谱显示开关、歌词字号滑块都在顶栏「⋯」；窗口半透明材质。
- **频谱**：真实 FFT（vDSP，约 60 Hz，56 个对数频带）；运行期用 `MTKView` + Metal 片元着色器按最高 60fps（与 60Hz 分析对齐，低刷新率屏幕跟随屏幕）绘制分段 LED 柱（亚格平滑、连续峰值帽），时间型 attack/release/峰值弹道；失焦、遮挡或暂停时停止刷新与分析，后台只保留播放与续播持久化（约 1% CPU）；离屏渲染仍走 SwiftUI Canvas；Metal 初始化失败时也会记录日志并自动退回 Canvas。可在「⋯」关闭显示，歌词区域会占满释放出的高度，同时停止频谱分析。
- **系统集成**：F7/F8/F9 媒体键与 Control Center；切歌系统通知（可在「⋯」关闭）。

## 界面

顶栏是原生窗口外框：系统红绿灯、视图分段控件、资料库来源菜单、定位当前播放与「⋯」设置。左侧栏是播放列表、媒体库、历史记录、最常播放。右侧面板依次是封面、评分、曲名/格式、作词作曲、歌词与频谱。底部是播放控制、进度条与音量。

## 系统要求与构建

macOS 14 及以上，Apple 芯片（仅 arm64，不做 Intel 兼容），构建需要 Swift 5.9+ / Xcode 命令行工具。

```bash
./build.sh                       # swift build -c release + 组装 .app
open build/Nocturne.app
./tools/make-dmg.sh              # → build/Nocturne-<版本>.dmg
```

- App 为 ad-hoc 签名；DMG 内附 `首次打开.command` 与 `请先看我.txt`，首次打开用它清掉隔离标记即可。
- 首次启动为空资料库：可选文件夹导入，或点「载入示例资料库」（示例曲目没有音频文件）。
- 缓存目录：`~/Library/Application Support/local.aria.music/`，可用 `MUSIC_CACHE_DIR` 重定向。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌘O` / `⌘R` | 导入文件夹 / 重新扫描资料库 |
| `空格` | 播放 / 暂停（过滤框输入时留给输入） |
| `Esc` | 退出过滤框，把键盘还给播放器 |
| `⌘←` / `⌘→` | 上一首 / 下一首 |
| `⇧⌘M` | 切换播放模式 |
| `⇧⌘L` | 搜索歌词… |

## 开发与验证

```bash
./build/Nocturne.app/Contents/MacOS/Music --self-test [音乐文件夹]   # 49 项无窗口自检
./build/Nocturne.app/Contents/MacOS/Music --resource-check
./build/Nocturne.app/Contents/MacOS/Music --render-ui /tmp/ui.png
./build/Nocturne.app/Contents/MacOS/Music --render-transport /tmp/transport.png 2
./build/Nocturne.app/Contents/MacOS/Music --render-icons /tmp/modes.png
open build/Nocturne.app --args --autoplay 20
```

- `--import <目录>` 启动即扫描；`--filter <词>` 过滤。
- `--opacity` / `--blur` / `--lyrics-font-size` / `--column-widths` / `--hide-spectrum` 只作用于本次启动，不写回设置。
- 源码在 `Sources/MusicApp/`（歌词在 `Lyrics/`，界面在 `Views/`），设计稿与实施文档在 `docs/superpowers/`，截图与图标脚本在 `tools/`。

## 已知限制

- 不支持 `.m3u` 导入导出、AirPlay。
- 扫描上限 20,000 首；历史记录只累计播放次数，没有逐次时间戳；增量扫描判据是 mtime + 文件大小。
