import Foundation
import WidgetKit

/// 主 App ↔ 小组件扩展的共享快照。
///
/// 主 App 在切歌/播放状态变化时把这份结构写进 App Group 容器并请求刷新；
/// 扩展（SylaraWidgets）只读它，不做任何网络或 SwiftData 访问——跨进程
/// 共享 SwiftData 不可靠，一行 JSON 是唯一稳定的通道。
struct WidgetSnapshot: Codable {
    /// 当前歌的 id：封面异步导出回写时用它确认快照还是这首歌。
    var songID: String?
    var title: String = ""
    var artist: String = ""
    var isPlaying: Bool = false
    var queueTitle: String = ""
    /// App Group 容器里的封面文件名（"artwork.png"）。nil = 无封面占位。
    var artworkFile: String?
    /// 接下来要播的队列（medium 2×4 的"接下来"列表），最多 5 条。
    var upcoming: [UpcomingSong] = []
    var updatedAt: Date = Date()

    struct UpcomingSong: Codable {
        var title: String
        var artist: String
    }
}

/// 快照的读写与刷新请求。主 App 调 `write`；扩展只调 `read`。
enum WidgetSnapshotStore {
    static let appGroupID = "group.com.sylara.ios"
    static let artworkFileName = "widget-artwork.png"

    /// 无签名直装等场景下 App Group 可能不可用：所有方法都容错返回。
    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var snapshotURL: URL? {
        containerURL?.appendingPathComponent("now-playing.json")
    }

    static var artworkURL: URL? {
        containerURL?.appendingPathComponent(artworkFileName)
    }

    static func read() -> WidgetSnapshot? {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// 写快照并请求系统立刻刷新小组件（主 App 进程调用）。
    static func write(_ snapshot: WidgetSnapshot) {
        guard let url = snapshotURL else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
