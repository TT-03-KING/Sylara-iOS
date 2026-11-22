import Foundation
import Network
import Observation
import UIKit

/// 局域网直连同步。
///
/// iCloud / CloudKit 需要付费开发者账号与 iCloud 权限，个人自签的包里`CKContainer`
/// 一碰就崩，所以这条路在自签环境下走不通。这里换成完全不需要账号与服务器的做法：
///
/// - 两台设备连同一个 Wi-Fi，各自点一次「与附近设备同步」；
/// - 双方用 Bonjour（`_sylara-sync._tcp`）互相广播；
/// - 谁先发现对方就发起一条 TCP 连接，交换「歌单与喜爱」的 JSON 快照；
/// - 两边各收各的，用与「导入歌单与喜爱」完全相同的合并逻辑落库。
///
/// 合并语义是并集（按歌曲信息匹配、同名歌单合并），所以两边各自发一次、收一次
/// 之后状态一致，不需要协商谁是主设备。
///
/// 传输是明文，只走局域网、只持续几秒；同步的是歌曲清单与歌单，不含音频文件。
@MainActor
@Observable
final class LocalSyncService {
        /// 附近发现的设备。名字来自 Bonjour 广播，就是对方的手机名。
    struct Peer: Identifiable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    enum Phase: Equatable {
        case idle
        case browsing
        case exchanging(String)
        case finished
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var peers: [Peer] = []

    /// Bonjour 服务类型。Info.plist 的 `NSBonjourServices` 里必须声明同一个值，
    /// 否则浏览会被系统静默拒绝。
    static let serviceType = "_sylara-sync._tcp"
    /// 单次交换的时限。找不到对方不算错误——搜索是一个可以一直开着的状态。
    private static let exchangeTimeout: Duration = .seconds(25)

    private let queue = DispatchQueue(label: "sylara.local-sync")
    /// 每次搜索的随机标记，拼在广播名后面。Bonjour 会把本机也列进浏览结果，
    /// 用这个名字尾巴把自己的广播排掉，比比较设备名可靠（两台同名手机很常见）。
    private let sessionTag = String(UUID().uuidString.prefix(6))
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connections: [NWConnection] = []
    private var timeoutTask: Task<Void, Never>?
    /// 本次会话已经合并过对方的快照，就不再接受第二条连接。
    private var didMerge = false
    private var mergeHandler: ((Data) -> Void)?
    private var snapshot: Data?
    /// 本次搜索广播出去的名字（不含会话标记）。
    private var broadcastName = ""

    var isBrowsing: Bool { phase == .browsing }

    /// 打开搜索：同时开始广播自己与浏览别人。两台设备都要处于这个状态，任何
    /// 一台在列表里点对方即可发起交换。
    ///
    /// `deviceName` 由调用方从设置里取：iOS 16 起系统不再把真实设备名交给
    /// 没有相应权限的包（自签永远没有），只能自己命名一次。
    func startBrowsing(snapshot: Data, deviceName: String, merge: @escaping (Data) -> Void) {
        switch phase {
        case .browsing, .exchanging:
            return
        case .idle, .finished, .failed:
            break
        }
        self.snapshot = snapshot
        let cleaned = Self.sanitized(deviceName)
        broadcastName = cleaned.isEmpty ? Self.defaultDeviceName : cleaned
        mergeHandler = merge
        didMerge = false
        peers = []
        phase = .browsing
        AppLog.log("Local sync browsing, \(snapshot.count) bytes")

        startListening()
        startBrowsingServices()
    }

    /// 用户点了列表里的某台设备。
    func sync(with peer: Peer) {
        guard phase == .browsing else { return }
        phase = .exchanging(peer.name)
        AppLog.log("Local sync connecting to \(peer.name)")
        connect(to: peer.endpoint)

        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.exchangeTimeout)
            guard let self, case .exchanging = self.phase, !self.didMerge else { return }
            self.finish(merged: false, reason: "与「\(peer.name)」的连接超时。确认对方停留在同步页面，再试一次。")
        }
    }

    func stop() {
        finish(merged: didMerge)
    }

    // MARK: - 监听与浏览

    private func startListening() {
        do {
            let listener = try NWListener(using: .tcp)
            listener.service = NWListener.Service(
                name: "\(broadcastName)~\(sessionTag)",
                type: Self.serviceType
            )
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.stateUpdateHandler = { state in
                if case let .failed(error) = state {
                    AppLog.log("Local sync listener failed: \(error.localizedDescription)")
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            AppLog.log("Local sync listener could not start: \(error.localizedDescription)")
        }
    }

    private func startBrowsingServices() {
        let browser = NWBrowser(
            for: .bonjour(type: Self.serviceType, domain: nil),
            using: .tcp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let peers: [Peer] = results.compactMap { result in
                var displayName = "附近设备"
                if case let .service(serviceName, _, _, _) = result.endpoint {
                    let parts = serviceName.split(separator: "~", maxSplits: 1)
                    // 尾巴是本机的会话标记 → 这是自己，跳过。
                    if parts.count == 2, String(parts[1]) == self?.sessionTag { return nil }
                    displayName = parts.first.map(String.init) ?? serviceName
                }
                return Peer(
                    id: String(describing: result.endpoint),
                    name: displayName,
                    endpoint: result.endpoint
                )
            }
            Task { @MainActor in self?.peers = peers }
        }
        browser.stateUpdateHandler = { state in
            if case let .failed(error) = state {
                AppLog.log("Local sync browser failed: \(error.localizedDescription)")
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    // MARK: - 连接与交换

    private func connect(to endpoint: NWEndpoint) {
        guard !didMerge, connections.count < 2 else { return }
        let connection = NWConnection(to: endpoint, using: .tcp)
        performExchange(on: connection)
    }

    /// 对方主动连过来：直接交换。发起方在列表里点了这台设备，等于已经确认过。
    private func accept(_ connection: NWConnection) {
        guard !didMerge, connections.count < 2 else {
            connection.cancel()
            return
        }
        performExchange(on: connection)
    }

    /// 连上后的动作对两端完全一样：先把自己的发过去，再收对方的，然后合并。
    ///
    /// Network.framework 的回调在后台队列上，所以 `self` 的一切状态改动都跳回
    /// 主线程做——`phase`、`didMerge` 都是主线程隔离的。
    private func performExchange(on connection: NWConnection) {
        guard let snapshot else { return }
        connections.append(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Self.sendFrame(snapshot, on: connection) { error in
                    if let error {
                        AppLog.log("Local sync send failed: \(error.localizedDescription)")
                        return
                    }
                    Self.receiveFrame(on: connection) { data in
                        guard let data else { return }
                        Task { @MainActor in self?.handleIncoming(data) }
                    }
                }
            case let .failed(error):
                AppLog.log("Local sync connection failed: \(error.localizedDescription)")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func handleIncoming(_ data: Data) {
        guard !didMerge else { return }
        didMerge = true
        mergeHandler?(data)
        finish(merged: true)
    }

    private func finish(merged: Bool, reason: String? = nil) {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        browser?.cancel()
        browser = nil
        for connection in connections {
            connection.cancel()
        }
        connections.removeAll()
        snapshot = nil
        mergeHandler = nil
        peers = []
        if let reason {
            phase = .failed(reason)
            AppLog.log("Local sync failed: \(reason)")
        } else if merged {
            phase = .finished
            AppLog.log("Local sync finished, merged")
        } else {
            phase = .idle
        }
    }

    // MARK: - 帧协议

    /// 4 字节大端长度 + JSON。单连接只发一帧、只收一帧，够用且不容易写错。
    private nonisolated static func sendFrame(_ data: Data, on connection: NWConnection, completion: @escaping (Error?) -> Void) {
        var framed = Data(capacity: data.count + 4)
        var length = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(data)
        connection.send(content: framed, completion: .contentProcessed { error in
            completion(error)
        })
    }

    private nonisolated static func receiveFrame(on connection: NWConnection, completion: @escaping (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, error in
            guard let header, header.count == 4, error == nil else {
                completion(nil)
                return
            }
            let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            // 上限 32 MB：一份歌单快照远小于这个数，超出说明对面不是同类客户端。
            guard length > 0, length < 32 * 1024 * 1024 else {
                completion(nil)
                return
            }
            receiveBody(on: connection, remaining: length, buffer: Data(capacity: length), completion: completion)
        }
    }

    private nonisolated static func receiveBody(
        on connection: NWConnection,
        remaining: Int,
        buffer: Data,
        completion: @escaping (Data?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 1 << 20)) { chunk, _, isComplete, error in
            var buffer = buffer
            if let chunk { buffer.append(chunk) }
            if buffer.count >= remaining {
                completion(buffer)
            } else if isComplete || error != nil {
                completion(nil)
            } else {
                receiveBody(on: connection, remaining: remaining, buffer: buffer, completion: completion)
            }
        }
    }

    // MARK: - 本机名称

    /// 用户没填名字时用的默认名。
    ///
    /// iOS 16 之后 `UIDevice.current.name` 只返回机型名（"iPhone"），因为它被
    /// 当成隐私数据了。两台手机于是都叫 "iPhone"，列表里根本无法区分——所以
    /// 默认名后面缀一小段本机标识，至少让它不重名。用户想要真名，去设置里填。
    static var defaultDeviceName: String {
        let system = sanitized(UIDevice.current.name)
        let generic = ["iphone", "ipad", "ipod touch", "apple vision pro", "simulator"]
        if !system.isEmpty, !generic.contains(system.lowercased()) {
            return system
        }
        let model = sanitized(UIDevice.current.model)
        let base = model.isEmpty ? (system.isEmpty ? "Sylara" : system) : model
        guard let suffix = UIDevice.current.identifierForVendor?.uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(4) else {
            return base
        }
        return "\(base) \(suffix)"
    }

    /// Bonjour 的服务名有长度上限（63 字节），且 `/` `~` 之类的字符会被我们
    /// 自己的分隔协议误读，所以统一过一遍。
    static func sanitized(_ name: String) -> String {
        let trimmed = name
            .replacingOccurrences(of: "~", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(24))
    }
}
