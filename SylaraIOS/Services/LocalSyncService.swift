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
    enum Phase: Equatable {
        case idle
        case searching
        case syncing
        case finished(Int)
        case failed(String)
    }

    private(set) var phase: Phase = .idle

    /// Bonjour 服务类型。Info.plist 的 `NSBonjourServices` 里必须声明同一个值，
    /// 否则浏览会被系统静默拒绝。
    static let serviceType = "_sylara-sync._tcp"
    /// 单次同步的总时限。找不到对方、对方不响应都在这之内结束，不留悬着的状态。
    private static let timeout: Duration = .seconds(25)

    private let queue = DispatchQueue(label: "sylara.local-sync")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connections: [NWConnection] = []
    private var timeoutTask: Task<Void, Never>?
    /// 本次会话已经合并过对方的快照，就不再接受第二条连接。
    private var didMerge = false
    private var mergeHandler: ((Data) -> Void)?
    private var snapshot: Data?

    var isRunning: Bool {
        switch phase {
        case .searching, .syncing: return true
        default: return false
        }
    }

    /// 开始一次同步。`snapshot` 是本次要发出去的快照（歌单与喜爱），
    /// `merge` 收到对方快照时调用，交回主线程执行。
    func start(snapshot: Data, merge: @escaping (Data) -> Void) {
        guard !isRunning else { return }
        self.snapshot = snapshot
        mergeHandler = merge
        didMerge = false
        phase = .searching
        AppLog.log("Local sync started, \(snapshot.count) bytes")

        startListening()
        startBrowsing()

        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.timeout)
            guard let self, self.isRunning else { return }
            if self.didMerge {
                self.finish(merged: true)
            } else {
                self.finish(merged: false, reason: "没找到另一台设备。确认两台手机连的是同一个 Wi-Fi，并同时点了同步。")
            }
        }
    }

    func cancel() {
        finish(merged: didMerge)
    }

    // MARK: - 监听

    private func startListening() {
        do {
            let listener = try NWListener(using: .tcp)
            listener.service = NWListener.Service(
                name: Self.deviceName,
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

    private func startBrowsing() {
        let parameters = NWParameters.tcp
        let browser = NWBrowser(
            for: .bonjour(type: Self.serviceType, domain: nil),
            using: parameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let endpoint = results.first?.endpoint else { return }
            Task { @MainActor in self?.connect(to: endpoint) }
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
        // 已经拿到过对方数据，或者已经在连了，就不重复发起。
        guard !didMerge, connections.count < 2 else { return }
        let connection = NWConnection(to: endpoint, using: .tcp)
        performExchange(on: connection)
    }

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
                Task { @MainActor in self?.phase = .syncing }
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
        if let reason {
            phase = .failed(reason)
            AppLog.log("Local sync failed: \(reason)")
        } else {
            phase = .finished(merged ? 1 : 0)
            AppLog.log("Local sync finished, merged=\(merged)")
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

    private static var deviceName: String {
        UIDevice.current.name.isEmpty ? "Sylara" : UIDevice.current.name
    }
}
