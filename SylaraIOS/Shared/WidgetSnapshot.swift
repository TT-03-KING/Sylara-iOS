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
    /// 写入快照那一刻的播放位置 / 总时长（秒）。锁屏进度条靠它 + 快照时间
    /// 在扩展里自行推算，主 App 不必每 0.2 s 写一次磁盘。
    var playbackPosition: Double = 0
    var playbackDuration: Double = 0
    var queueTitle: String = ""
    /// App Group 容器里的封面文件名（"widget-artwork.png"）。nil = 无封面占位。
    var artworkFile: String?
    /// 接下来要播的队列（medium 2×4 的"接下来"列表），最多 5 条。
    var upcoming: [UpcomingSong] = []
    var updatedAt: Date = Date()

    struct UpcomingSong: Codable {
        /// 队列歌曲 id：封面文件名与回写定位都靠它。
        var songID: String = ""
        var title: String = ""
        var artist: String = ""
        /// App Group 容器里的队列封面文件名，nil = 还没异步导出。
        var artworkFile: String?
    }
}

/// 快照的读写与刷新请求。主 App 调 `write`；扩展只调 `read`。
///
/// App Group ID **不能在代码里写死**：
/// SideStore / AltStore 用免费账号重签时，若 `group.com.sylara.ios` 已被别的
/// 团队注册，会另注册一个「原名 + 你的 Team ID」的 group，把新名字只写进
/// `Info.plist` 的 `ALTAppGroups`，二进制里原本的名字不再被授权。写死原名时
/// `containerURL(forSecurityApplicationGroupIdentifier:)` 返回 nil，主 App
/// 跳过写快照，小组件就一直是占位。LiveContainer 的 LCSharedUtils 也是靠
/// 遍历 ALTAppGroups 才找到自己该用哪个 group。
///
/// 因此这里运行时收集所有候选（源码声明 / ALTAppGroups / Info.plist 全表 /
/// 最终签名的 embedded.mobileprovision / SideStore 公共 group），逐个用
/// containerURL + 可写探针验证，并把快照写进**全部**可用容器：主 App 与扩展
/// 万一被签到了不同 group，也能读到同一份数据。
enum WidgetSnapshotStore {
    /// 正常签名（付费账号 / Xcode 直装）下使用的 group。
    static let defaultAppGroupID = "group.com.sylara.ios"
    /// SideStore 为当前账号注册的公共 group。IPA 的 Info.plist 预置 ALTAppGroups
    /// 后，重签时会被授权给主 App 与扩展（LiveContainer 也用这个通道）。
    static let sideStoreAppGroupID = "group.com.SideStore.SideStore"

    static let artworkFileName = "widget-artwork.png"
    private static let snapshotFileName = "now-playing.json"
    private static let probeDirectoryName = ".sylara-container-probe"

    /// 收集到的候选，供诊断日志使用。
    static let candidateGroupIDs: [String] = buildCandidateGroupIDs()

    struct UsableGroup {
        let id: String
        let url: URL
    }

    /// 所有真正可写的共享容器。空数组 = 侧载签名没给 App Group。
    static let usableGroups: [UsableGroup] = buildUsableGroups()

    /// 可读容器：只要 `containerURL` 拿得到就算，不要求能写。
    ///
    /// 小组件扩展里创建探针目录可能失败（扩展的沙箱更严、共享容器只读），
    /// 若读也依赖 `usableGroups`，扩展会认为一个容器都没有 → 快照和封面
    /// 全部读不到，表现为"锁屏没歌名、桌面没封面"。主 App 写的同一份数据
    /// 其实就在容器里，所以读路径绝不能带写探针。
    static let readableGroups: [UsableGroup] = buildReadableGroups()

    /// 写入目标：只要系统认可这个 group 并返回容器路径就写，不再要求预先
    /// 建探针目录。侧载签名下容器往往已经存在且可写，但创建临时探针目录
    /// 会因为权限细节失败；旧实现把它当成"容器不可用"，直接跳过**全部**
    /// 快照与封面写入，主 App 一个字节都不落盘——扩展读路径再正确也读到
    /// 空。真正能不能写，交给下面 `write` 里的 `try?` 结果说话。
    static var containerURLs: [URL] { readableGroups.map { $0.url } }

    /// 探针探测出的"确实可写"容器，仅用于诊断对比，不再作为写入门槛。
    static var writableGroupIDs: [String] { usableGroups.map(\.id) }

    /// 读取来源（可读即可，包含暂时不可写的容器）。
    static var readContainerURLs: [URL] { readableGroups.map { $0.url } }

    /// 兼容旧调用点：主容器（写入逻辑已改为遍历全部容器）。
    static var containerURL: URL? { containerURLs.first }

    static var snapshotURL: URL? {
        containerURL?.appendingPathComponent(snapshotFileName)
    }

    static var artworkURL: URL? {
        containerURL?.appendingPathComponent(artworkFileName)
    }

    /// 所有容器里的当前封面路径，写入时逐个落盘。
    static var artworkURLs: [URL] {
        artworkURLs(for: artworkFileName)
    }

    /// 指定文件名在所有容器里的路径（队列封面用 songID 做文件名）。
    static func artworkURLs(for file: String) -> [URL] {
        containerURLs.map { $0.appendingPathComponent(file) }
    }

    /// 清掉旧的队列封面，避免每切一首歌就残留几张 PNG 在共享容器里。
    static func clearQueueArtwork() {
        let fileManager = FileManager.default
        for container in containerURLs {
            guard let files = try? fileManager.contentsOfDirectory(
                at: container,
                includingPropertiesForKeys: nil
            ) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("widget-queue-") {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    /// 一行诊断，导出日志里能直接看出签名/沙箱到底给了哪些 group。
    /// readable = containerURL 拿得到（读写都靠它）；writable = 探针建目录
    /// 成功。两者分开，才能区分"签名没授权"和"探针误判"——后者会导致主
    /// App 跳过全部写入，是小组件全空的隐藏根因。
    static var groupDiagnostics: String {
        func join(_ ids: [String]) -> String { ids.isEmpty ? "none" : ids.joined(separator: ",") }
        return "readable=[\(join(readableGroups.map(\.id)))] writable=[\(join(writableGroupIDs))] candidates=[\(join(candidateGroupIDs))]"
    }

    /// 遍历所有可读容器读第一份有效快照。
    static func read() -> WidgetSnapshot? {
        for container in readContainerURLs {
            let url = container.appendingPathComponent(snapshotFileName)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) {
                return snapshot
            }
        }
        return nil
    }

    /// 写快照并请求系统立刻刷新小组件（主 App 进程调用）。
    ///
    /// 每次写入都强制刷新 updatedAt：封面文件名固定（widget-artwork.png），
    /// 扩展进程的封面缓存靠这个版本戳区分切歌后变化的新图，否则一直显示
    /// 旧封面。
    static func write(_ snapshot: WidgetSnapshot) {
        var snapshot = snapshot
        snapshot.updatedAt = Date()
        // 播放页点击暂停/切歌时同步写 App Group 文件并刷新 timelines，会让
        // 主线程多等一拍。编码和文件 IO 都在后台做，WidgetCenter 本身可跨线程。
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            for container in containerURLs {
                try? data.write(
                    to: container.appendingPathComponent(snapshotFileName),
                    options: .atomic
                )
            }
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// 扩展按文件名找封面：可能在任意一个可读容器里。
    static func existingArtworkURL(for file: String) -> URL? {
        for container in readContainerURLs {
            let url = container.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    // MARK: - App Group 解析

    private static func buildCandidateGroupIDs() -> [String] {
        var seen = Set<String>()
        var result: [String] = []

        func add(_ raw: String) {
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard id.hasPrefix("group."), id.count > 6, !seen.contains(id) else { return }
            seen.insert(id)
            result.append(id)
        }

        func collect(_ value: Any) {
            if let string = value as? String {
                add(string)
            } else if let array = value as? [Any] {
                for item in array { collect(item) }
            } else if let dict = value as? [String: Any] {
                for item in dict.values { collect(item) }
            }
        }

        // 1. 源码声明：付费账号 / Xcode 直签时就是它。
        add(defaultAppGroupID)

        // 2. SideStore/AltStore 重签后注入的新名字（key 名固定为 ALTAppGroups，
        //    值可能是数组也可能是单个字符串）。
        let info = Bundle.main.infoDictionary ?? [:]
        if let groups = info["ALTAppGroups"] as? [String] {
            groups.forEach(add)
        } else if let single = info["ALTAppGroups"] as? String {
            add(single)
        }

        // 3. 扫整个 Info.plist：防侧载工具换了 key 名或塞在嵌套字典里。
        for value in info.values { collect(value) }

        // 4. 最终签名的真实授权：embedded.mobileprovision 是 CMS 包着的 plist，
        //    里面的 group.* 字符串是明文，逐字节扫出来最可靠。
        if let data = provisioningProfileData() {
            for id in scanGroupIDs(in: data) { add(id) }
        }

        // 5. 最后的兜底：SideStore 自己那个一定存在的公共 group。
        add(sideStoreAppGroupID)

        return result
    }

    private static func buildUsableGroups() -> [UsableGroup] {
        let fileManager = FileManager.default
        var groups: [UsableGroup] = []
        var seen = Set<String>()
        for id in candidateGroupIDs {
            guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: id) else {
                continue
            }
            // containerURL 对未授权的 group 偶尔也会返回路径，写个探针目录
            // 确认这个容器真的可写，否则会把快照写进读不出来的地方。
            let probe = url.appendingPathComponent(probeDirectoryName, isDirectory: true)
            do {
                try fileManager.createDirectory(at: probe, withIntermediateDirectories: true)
            } catch {
                continue
            }
            let standardized = standardize(url)
            if seen.insert(standardized).inserted {
                groups.append(UsableGroup(id: id, url: url))
            }
        }
        return groups
    }

    /// 可读容器：只要系统认可这个 group 并返回容器路径就算，不要求可写。
    /// 扩展沙箱里创建探针目录常失败，读路径不能跟着失败。
    private static func buildReadableGroups() -> [UsableGroup] {
        let fileManager = FileManager.default
        var groups: [UsableGroup] = []
        var seen = Set<String>()
        for id in candidateGroupIDs {
            guard let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: id) else {
                continue
            }
            let standardized = standardize(url)
            if seen.insert(standardized).inserted {
                groups.append(UsableGroup(id: id, url: url))
            }
        }
        return groups
    }

    private static func standardize(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private static func provisioningProfileData() -> Data? {
        let locations = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        ]
        for url in locations.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
        }
        return nil
    }

    /// 从任意二进制里提取 `group.xxx`（字母、数字、点、短横、下划线）。
    private static func scanGroupIDs(in data: Data) -> [String] {
        let bytes = [UInt8](data)
        let marker = Array("group.".utf8)
        guard bytes.count >= marker.count else { return [] }
        var result: [String] = []
        var index = 0
        while index <= bytes.count - marker.count {
            guard bytes[index] == marker[0],
                  Array(bytes[index..<(index + marker.count)]) == marker else {
                index += 1
                continue
            }
            var end = index + marker.count
            while end < bytes.count, isGroupCharacter(bytes[end]) { end += 1 }
            if let id = String(bytes: bytes[index..<end], encoding: .utf8) {
                result.append(id)
            }
            index = max(end, index + 1)
        }
        return result
    }

    private static func isGroupCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122, 45, 46, 95: return true
        default: return false
        }
    }
}
