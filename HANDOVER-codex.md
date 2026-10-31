# 交接文档：歌词/进度条 seek 失同步问题（已修复）

> 交接对象：Codex
> 仓库：`TT-03-KING/Sylara-iOS`（`SylaraIOS/`，iOS 17+ / SwiftUI / SwiftData）
> 最新提交：`b07d5c9`
> 状态：**已修复并在真机验证通过**（用户确认"确实是精准定位了"）

---

## 1. 一句话结论

App 播放系统音乐库歌曲时用的是 `AVPlayer` + `ipod-library://` 伪 URL。**Apple 对 FLAC 这类容器默认只提供「近似时间定位」（approximate random access by time）**，所以 seek 只移动了播放器的时钟，没有移动解码器。

修复核心是一行 asset 选项：

```swift
let asset = AVURLAsset(
    url: url,
    options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
)
let item = AVPlayerItem(asset: asset)
```

Apple 文档原文（`AVURLAssetPreferPreciseDurationAndTimingKey`）：

> 默认值 `false` 对仅播放足够，因为 **AVPlayer 在全精度不可用时只支持近似的时间定位**。QuickTime / MPEG-4 自带足够时间信息；**其它容器格式无法在不解析媒体内容的情况下准确计算时长与时间**。

FLAC 属于"其它格式"。设为 `true` 后 AVFoundation 会解析内容以提供精确随机访问。

---

## 2. 用户报告过的全部症状（供理解上下文）

按出现顺序：

1. 正常连续播放歌词正确；**拖动进度条后歌词与声音对不上**。
2. 拖动后差十几秒，且**每次拖同一位置听到的音频都不同**。
3. 进度条走到结尾时**音频还在开头播放**，然后直接切下一首。
4. 换播放方案后一度**无论点什么歌都锁在同一首**（系统播放器队列 API 误用）。
5. 修复后又出现：**首次播放加载要 4 秒**、**第一次播放没有锁屏封面**。

这些都源自同一个底层原因，加上几次中间方案的副作用（见第 5 节）。

---

## 3. 最终代码状态（改动清单）

### 3.1 `SylaraIOS/Services/AudioPlayerService.swift`（核心）

| 位置 | 改动 | 说明 |
|---|---|---|
| L964 `prepareAVPlayer` | **用 `AVURLAsset` + `AVURLAssetPreferPreciseDurationAndTimingKey: true` 构建 item** | 本次修复的根本 |
| L964 `prepareAVPlayer` | 创建 item 后**不再立即 seek、也不立即播放**，只记录 `pendingStartAt` / `pendingAutoplay` | `AVPlayerItem` 初始为 `.unknown`，此时 seek 会被静默丢弃 |
| L1050 `applyPendingStartPosition` | 在 `handleAVPlayerItemStatus` 收到 `.readyToPlay` 时才执行 seek，**seek 完成回调里才启动播放** | 设 `rate` 会取消在飞的 seek |
| L482 `seek(to:)` | 新增**手势合并闸门**：重建进行中或距上次 seek < 0.35s 则忽略并记日志 | 修复"一次拖动产生两次 `onEnded`"（SwiftUI 手势被重新挂载） |
| L482 `seek(to:)` | item 未就绪时把目标存入 `pendingStartAt` 并推迟，不丢 | 与 ready-gating 配合 |
| L559 `seekInPlace` | 原地 seek（先 `pause` 刷新解码器 → 带容差 seek → 完成回调里恢复播放） | 仅在 item 已 `.readyToPlay` 时调用 |
| L1541 `checkPlaybackEnd` | 要求**连续两次 tick** 都到末尾才切歌 | 单次时钟跳变不再触发切歌 |
| L1121 `warmArtwork` | 歌曲开始时**并行解码封面并写回缓存**，完成后调 `rebuildWithArtworkIfCurrent` 贴到已发布载荷 | 修复"第二次播放才有封面" |
| L1208 `prepareSystemPlayer` | 保留为**兜底**（`assetURL == nil` 时使用） | 见第 5 节，不要作为主路径 |

已删除（`b07d5c9`）：

- `usesMediaCache` 开关
- `beginMediaLibraryPlayback`（转码后播放本地副本）
- `prefetchUpcomingMedia`（预取下一首转码）
- `isPreparingMedia` 状态

### 3.2 `SylaraIOS/Services/MediaCacheService.swift`

**文件已清空**，只保留一段说明性注释（原实现 344 行已删除）。

> 注：沙箱拒绝删除文件，故以清空代替。Codex 可直接 `rm` 该文件并从 `project.yml` 无需改动（XcodeGen 按目录扫描）。

### 3.3 `SylaraIOS/Support/AppDirectories.swift`

- 删除 `mediaCacheDirectory`
- 在 `prepare()` 中新增**遗留目录清理**：若存在 `Application Support/Sylara/MediaCache` 则整体删除，自动回收用户设备上最多 4GB 的旧缓存

### 3.4 `SylaraIOS/Support/SettingKey.swift`

- 删除 `mediaCacheLimitGB`

### 3.5 `SylaraIOS/Features/Settings/SystemSettingsViews.swift`

- 删除「媒体缓存」Section（占用显示 + 清除按钮）及其 `@State mediaCacheSize` 与 `refreshMediaCacheSize()`

### 3.6 `SylaraIOS/Features/Player/NowPlayingView.swift`

- 删除「正在准备…」提示（转码专用）及其动画
- 保留「缓冲中…」（`isBuffering`），语义不同

### 3.7 `SylaraIOS/Shared/ArtworkView.swift`

- 新增 `store(_:songID:artworkKey:maxSide:)`：**用值类型键写缓存**，供跨 `await` 的解码路径使用（不能跨 `await` 再读 `@Model`，曾导致崩溃）
- `imageKey(for:maxSide:)` 改为委托给 `artworkKey(songID:key:maxSide:)`
- **注意**：参数曾命名为 `artworkKey`，与方法名重名导致 `cannot call value of non-function type 'String'` 编译错误（提交 `e67f5b2` 已修）。**如后续再改此方法，勿用 `artworkKey` 作参数名。**

### 3.8 `SylaraIOS/Services/NowPlayingService.swift`

- `scheduleArtworkFallback`：解码后**先写回缓存**再重建载荷（此前只贴载荷不写缓存，导致每次重建都 miss）
- `rebuildWithArtworkIfCurrent` 由 `private` 改为**内部可见**，供播放器预热封面后直接调用（`updateNowPlaying()` 有载荷签名缓存，封面变化不算签名变化，会被拒绝重建）

---

## 4. 关键不变量（修改时务必保持）

1. **不要在 `AVPlayerItem` 未 `.readyToPlay` 时 seek**，也不要在此阶段设 `rate`。
2. **不要在 seek 在飞时设置 `avPlayer.rate`**——会取消该 seek。
3. **媒体库歌曲走 `prepareAVPlayer` + precise timing asset**；`prepareSystemPlayer` 仅作 `assetURL` 缺失时的兜底。
4. 一次拖动手势只应产生**一次** `seek(to:)`（闸门依赖 `seekCoalesceWindow = 0.35`）。
5. 缓存/裁剪类逻辑已全部移除，**不要再引入"转码到本地副本"的方案**——precise timing 已解决精度问题，且用户明确反对大额磁盘占用。

---

## 5. 已证伪的方案（勿重复尝试）

按时间顺序，这些都试过且**无效或有害**：

| 方案 | 结果 |
|---|---|
| 加大 seek 容差 | 无效 |
| seek 前 `pause` 刷新解码器 | 无效 |
| 在目标位置**重建 `AVPlayerItem`** 后 seek | 无效（新 item 是 `.unknown`，seek 被丢弃） |
| 改用 `MPMusicPlayerController.applicationQueuePlayer` | **有害**：`setQueue(with:)` 不能替换该对象的队列，`nowPlayingItem` 慢一拍，导致声音与歌词差一首 |
| 系统播放器 + 队列描述符（`startItem` / `setStartTime`） | 仍不稳定，已回退 |
| 转码为本地 ALAC 副本（4GB 上限 + LRU + 预取） | **精度有效**，但引入 4 秒首播等待与磁盘占用，已被 precise timing 取代并删除 |
| `setQueue` 后手动 `nowPlayingItem =` | 无效，`nowPlayingItem` 不是选择起始曲的正确 API |

**教训**：出现"时钟对、声音不对"这类底层不一致时，先查 AVFoundation 的能力边界，而不是继续调整时序代码。

---

## 6. 已知遗留问题（与本 bug 无关）

《不搭》使用 `origin=libraryMetadata`（音乐文件内嵌歌词），该歌词比音频**整体早约 88 秒**（日志实测：内嵌歌词"还没明白"在 105.00s，用户 LRC 在 17.103s）。

- 这是**歌词源与音频版本不匹配**，不是 seek 问题
- 解决方式：用户为该曲导入自己的 LRC（`origin` 会变为 `imported`），与《孤独》一致
- 相关代码：`LyricsService.resolve(...)`、`isUsableLyrics(_:songTitle:)`（目前无"时长跨度与音频不匹配"的自动检测，可作为后续改进项）

---

## 7. 验证方式（真机）

日志关键字：

```
Preparing AVPlayer: ipod-library://item/item.flac?id=507
Seek requested (in place): 119.18s token=5 from 0.89s wasPlaying=true
Seek landed at 119.18s (requested 119.18s, drift -0.00s, completed=true, ...)
```

判断标准：

1. 拖动后**声音立即到达目标位置**（不是"时钟到了、声音没动"）
2. 同一位置连续拖三次，听到**同一段音频**
3. 拖到接近结尾 → 正常切下一首（不是从开头重播）
4. 首次播放**锁屏就有封面**
5. 日志中**不应再出现** `Media cache:` 任何行

---

## 8. 构建/发布环境备注

- CI：Codemagic（`codemagic.yaml`，workflow `ios-unsigned`），GitHub Actions 因账单配额耗尽暂不可用
- XcodeGen 在**同一 step 内**用 `curl` 下载并 `xcodegen generate`（PATH 不跨 step 保留）
- 无签名 IPA：`CODE_SIGNING_ALLOWED=NO` + 打包 `Payload`
- `SylaraIOS/Support/Info.plist`：`CFBundleShortVersionString = 5.0`，`CFBundleVersion = 20`

---

## 9. 相关提交

```
b07d5c9  Remove the media cache: precise asset timing made local copies unnecessary
e67f5b2  Fix artwork cache key shadowing that broke the build
5539862  Seek: request precise duration and timing on the asset; play library items directly again
d633028  Media cache: transcode library songs to local ALAC for exact seeking; 4GB LRU cap; prefetch next
00922bf  System player: select the start item through a queue descriptor (startItem + setStartTime)
b003060  Use system player for media-library songs: keep queue, set nowPlayingItem, guard stale reports, verify and fall back
9b81a1c  Seek only after AVPlayerItem is readyToPlay; start playback from the seek completion
1739d09  Play media-library songs through MPMusicPlayerController (AVPlayer cannot seek ipod-library FLAC)
743f9f2  Seek: coalesce duplicate seeks from gesture re-install; log scrub geometry
abc9268  Seek: rebuild player item at target (in-place seek did not move audio); start playback only after initial seek lands
e9cbfe0  Seek: pause before seeking so the decoder flushes; reset scrub state
8ee312d  Fix seek losing audio/clock sync on FLAC (tolerant seek + verification); fix long lyric lines wrapping
```

`5539862` 是**真正的修复**；`b07d5c9` 是**清理**。`d633028` 引入的方案已成为历史，其代码已删除，但保留了提交记录供参考。
