import Foundation
import Network

/// 当前网络是蜂窝还是 Wi-Fi。只用于在线音质上限，不做任何请求。
///
/// `NWPathMonitor` 的回调在私有队列上，用锁保护一个 Bool；读取是同步的，
/// 因此取流时可以直接问，不必把异步网络状态传遍调用链。
final class NetworkPathMonitor {
    static let shared = NetworkPathMonitor()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var cellular = false

    var usesCellular: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cellular
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let isCellular = path.usesInterfaceType(.cellular)
            self.lock.lock()
            self.cellular = isCellular
            self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "com.sylara.ios.network-path"))
    }
}
