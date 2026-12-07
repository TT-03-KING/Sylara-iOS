# 锁屏与桌面小组件方案（1×2 / 2×2 / 2×4）

状态：**已实施**（用户拍板：桌面 2×2 + 2×4，锁屏仅 1×2 rectangular，无控制按钮，深链进播放页）。

## 一、形态与内容

| 位置 | 形态 | 内容 | 点击行为 |
|---|---|---|---|
| 锁屏 | accessoryRectangular（≈1×2） | 歌名 + 歌手 + 播放状态小图标 | 深链打开播放页 |
| 锁屏 | accessoryCircular | 正方形小封面（无封面时用音符图标） | 深链打开播放页 |
| 桌面 | systemSmall（2×2） | 封面大图 + 歌名 + 歌手 + 播放状态 | 深链打开播放页 |
| 桌面 | systemMedium（可选二期） | 封面 + 当前队列前 3 首的"接下来"列表 | 深链打开队列面板 |

## 二、技术架构

1. **新 Target**：`SylaraWidgets`（WidgetKit app-extension）。
   - `project.yml` 加 target：type `app-extension`，iOS 17+，依赖 WidgetKit/SwiftUI；
   - bundle id `com.sylara.ios.widgets`，`NSExtensionPointIdentifier: com.apple.widgetkit-extension`；
   - XcodeGen 生成后随主 App 一起进 IPA（PlugIns/），无签名构建流程不变。
2. **数据通道（App Group）**：主 App 在切歌/播放状态变化时，把一份快照 JSON 写进
   App Group 容器（`group.com.sylara.ios`）：
   ```json
   { "title": "...", "artist": "...", "artworkFile": "cover-<id>.png",
     "isPlaying": true, "queueTitle": "...", "updatedAt": "..." }
   ```
   同时 `WidgetCenter.shared.reloadAllTimelines()` 让系统立刻刷新小组件。
   扩展只读快照，不做任何网络请求。
3. **封面**：快照里存的是已导出的封面文件名（写进 App Group 目录），扩展直接
   读文件，不走 CoverDiskCache（跨进程不可靠）。

## 三、已知限制与风险（先说清楚）

- **播放/暂停按钮做不了**：iOS 17 的交互式小组件里，AppIntent 在扩展进程执行，
  拿不到主 App 的 `AudioPlayerService`。要做控制按钮需要把播放内核迁到系统
  级共享（重大架构改动），一期不做——小组件是"看一眼 + 深链"，不是遥控器。
- **侧载 + App Group（真因与解法）**：SideStore/AltStore 用免费账号重签时，
  若 `group.com.sylara.ios` 已被别的团队注册，会另注册「原名 + 你的 Team ID」
  的 group，并**把新名字只写进 `Info.plist` 的 `ALTAppGroups`**。代码里写死
  原名时 `containerURL(forSecurityApplicationGroupIdentifier:)` 返回 nil，
  主 App 跳过写快照，小组件永远占位——日志表现为
  `Widget snapshot skipped: App Group unavailable`。
  因此 `WidgetSnapshotStore` **运行时解析** group：候选来自源码声明、
  `ALTAppGroups`、Info.plist 全表、以及 `embedded.mobileprovision` 里明文的
  `group.*`，逐个用 `containerURL` + 可写探针验证，并把快照写进**所有**可用
  容器（主 App 与扩展被签进不同 group 时也能读到同一份数据）。
  两个 Info.plist 预置 `ALTAppGroups = [group.com.SideStore.SideStore]`，
  两个 .entitlements 也声明该 group：这是 LiveContainer 验证过的通道，
  SideStore 重签时会把它授权给主 App 与扩展。
  构建侧保留 ldid 伪签名（Xcode 26+ 禁止设备构建 ad-hoc 签名）；
  PlumeImpactor 直签不支持 group 注册，安装渠道统一 SideStore/AltStore。
  安装后建议在 SideStore 里长按 App 执行一次 **Resign/Refresh**，
  确保 group 注册流程完整跑过。日志首行 `Widget App Group: resolved=[...]`
  直接给出签名实际授予的 group。
- **锁屏小组件需要 iOS 16+**（我们是 17+，无问题）。

## 四、实施顺序（约 2-2.5 天）

1. XcodeGen 加 target + App Group 能力 + 主 App 写快照（半天）
2. 三种形态的 Widget UI + 深链（1 天）
3. 真机验证：锁屏/桌面两处形态、免签安装下 App Group 是否生效（半天）

## 五、确认点（开工前需要用户拍板）

- [ ] 桌面只要 2×2，还是也要 medium 的"接下来"列表？
- [ ] 深链目标是播放页整页，还是直接展开到队列面板？
- [ ] 锁屏要 rectangular + circular 两个都要，还是只要 rectangular？
