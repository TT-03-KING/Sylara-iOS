# Sylara iOS

Sylara iOS 是桌面播放器的原生移动端版本，使用 SwiftUI、SwiftData、AVFoundation 与 MediaPlayer 构建，最低支持 iOS 17。

## 当前功能

- 导入本地音频文件，复制到应用沙盒并读取标题、歌手、专辑、封面、时长、内嵌歌词和同名 LRC。
- 读取系统媒体库中的歌曲；普通本地资源使用 AVPlayer，受版权保护的系统资源使用 MPMusicPlayerController。
- 播放队列、顺序播放、真随机、固定随机、列表循环和单曲循环。
- 后台播放、锁屏信息、锁屏播放控制与播放位置恢复。
- LRC 和增强 LRC 解析，支持逐字时间、原文/译文配对，以及译文行带时间时向原文映射逐字时间。
- 资料库、喜爱和歌单三个内容入口，支持独立搜索状态、多选、批量收藏、加入歌单和删除。
- 自定义歌单、按行展示、首曲封面、歌单内搜索、批量移除、单歌单及全部歌单导入导出。
- 喜爱歌单 JSON 合并导入导出；跨设备按歌曲标签匹配，找不到的歌曲会跳过。
- 主题、强调色、开屏时长、歌词字号和字重、封面密度、排序方式等设置导入导出。
- 设置导入导出只包含设置，不包含歌曲、喜爱列表或歌单。

## 工程生成

在 macOS 上安装 XcodeGen 后执行：

```bash
cd Sylara-ios
xcodegen generate
open SylaraIOS.xcodeproj
```

首次运行前需要在 Xcode 的 Signing & Capabilities 中选择开发团队。真机访问 Apple Music 媒体库时，系统会弹出媒体与 Apple Music 权限请求。

## 目录

```text
SylaraIOS/
  App/          应用入口、开屏、根导航
  Models/       SwiftData 歌曲、歌单和歌词模型
  Services/     导入、媒体库、播放、锁屏、歌词解析和设置
  Storage/      SwiftData 资料库状态
  Features/     音乐、喜爱、歌单、播放、歌词和设置界面
  Shared/       封面、玻璃组件、空状态和批量操作组件
  Resources/    资源目录
```

## 平台限制

- iOS 版本不包含桌面歌词、全局快捷键、托盘或桌面窗口功能。
- Apple Music 订阅歌曲是否可播放由系统媒体库和版权保护决定；受保护项目仍可通过系统播放器控制，但不能像本地文件一样直接读取音频数据。
