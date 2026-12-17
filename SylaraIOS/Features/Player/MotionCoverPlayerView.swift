import AVFoundation
import SwiftUI
import UIKit

/// 把本地缓存的动态封面（fragmented MP4）循环铺在播放页封面上。
struct MotionCoverPlayerView: UIViewRepresentable {
    let url: URL
    /// 视频当前是否可显示，供外层决定是否露出静态封面垫底。
    let onReadyChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        context.coordinator.onReadyChange = onReadyChange
        let view = PlayerView()
        attach(to: view, url: url, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        context.coordinator.onReadyChange = onReadyChange
        attach(to: uiView, url: url, coordinator: context.coordinator)
    }

    /// 不在 dismantle 里暂停/释放：封面切到歌词页再切回来时，播放器要沿用
    /// 同一个 AVPlayer，否则会从第 0 帧重新闪一遍。
    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        uiView.playerLayer.player = nil
    }

    private func attach(to view: PlayerView, url: URL, coordinator: Coordinator) {
        // AVPlayerLayer 所在的 UIView 默认会吞掉触摸；SwiftUI 的
        // .allowsHitTesting(false) 对 representable 底层 UIView 不保证传导，
        // 动态封面因此盖住了"点封面进歌词"的手势。在 UIKit 层直接关掉交互，
        // make/update 两条路径都经过这里，更新时也不会被重新打开。
        view.isUserInteractionEnabled = false
        let player = MotionCoverPlayerCache.shared.player(for: url)
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
            view.playerLayer.videoGravity = .resizeAspectFill
            coordinator.observeReady(for: view)
        }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

final class Coordinator {
    private var readinessObservation: NSKeyValueObservation?
    var onReadyChange: ((Bool) -> Void)?

    /// 只把 `isReadyForDisplay` 上报给 SwiftUI（静态封面据此垫底/让位），
    /// 不再在 layer 上做透明度和淡入动画：
    /// - 首帧未出、或回前台时解码器要重新从唯一的关键帧恢复（网易云兜底的
    ///   4s 单关键帧 MP4 尤其明显）导致 `isReadyForDisplay` 短暂为 false，
    ///   这时由静态封面在下面垫住，不露页面背景；
    /// - 就绪后隐藏静态封面，视频直接盖上来，避免 0→1 淡入造成"闪一下"。
    func observeReady(for view: MotionCoverPlayerView.PlayerView) {
        readinessObservation?.invalidate()
        let layer = view.playerLayer
        layer.opacity = 1
        report(layer.isReadyForDisplay)
        readinessObservation = layer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] layer, _ in
            self?.report(layer.isReadyForDisplay)
        }
    }

    private func report(_ ready: Bool) {
        // 统一异步到主线程：observeReady 会在 makeUIView/updateUIView 中被调用，
        // 同步改 SwiftUI State 会触发 "Modifying state during view update"。
        DispatchQueue.main.async { [weak self] in
            self?.onReadyChange?(ready)
        }
    }
}

/// 播放页的动态封面播放器缓存。
///
/// 一个 URL 一个 AVPlayer，跨“封面 ↔ 歌词”切换和短暂前后台保留状态。回前台
/// 时如果系统把视频暂停了，就从当前位置继续，而不是重建后从开头闪一遍。
@MainActor
final class MotionCoverPlayerCache {
    static let shared = MotionCoverPlayerCache()

    private var players: [URL: AVPlayer] = [:]
    private var observers: [URL: NSObjectProtocol] = [:]

    private init() {
        // `willEnterForeground` 比 `didBecomeActive` 更早：下拉通知收回来时，
        // 先把视频从当前位置恢复，才不会先露出静态封面那一帧。
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeForAppBecameActive()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumeForAppBecameActive()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.suspendForAppInactive()
            }
        }
    }

    /// 下拉锁屏 / 切后台前主动暂停：AVPlayerLayer 会保留当前这一帧，
    /// 回到前台从原位置续播即可；否则系统暂停视频渲染后可能把图层清空，
    /// 回来重新解码（网易云兜底 MP4 只有首帧一个关键帧）时会空一下闪屏。
    func suspendForAppInactive() {
        for player in players.values where player.timeControlStatus == .playing {
            player.pause()
        }
    }

    func player(for url: URL) -> AVPlayer {
        if let player = players[url] {
            return player
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        players[url] = player
        observers[url] = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak player] _ in
            // seek 是异步的：紧接着的 play() 可能在 seek 完成前生效，
            // 让播放器停在中间帧。等 seek 真正落地再续播，循环才稳定。
            player?.seek(to: .zero) { _ in
                player?.play()
            }
        }
        player.play()
        return player
    }

    func resumeForAppBecameActive() {
        for player in players.values {
            if let item = player.currentItem {
                let durationSeconds = item.duration.seconds
                // 后台播到末尾时 AVPlayerItemDidPlayToEndTime 可能没有送到，
                // item 就停在最后一帧；此时 actionAtItemEnd = .none 让 play()
                // 无法自行从头开始，动态封面看起来"卡住"。回到开头并在 seek
                // 完成后才继续播，避免 seek 与 play 竞态导致闪帧/卡帧。
                if durationSeconds.isFinite && durationSeconds > 0,
                   player.currentTime().seconds >= durationSeconds - 0.05 {
                    player.seek(to: .zero) { _ in
                        if player.timeControlStatus != .playing {
                            player.play()
                        }
                    }
                    continue
                }
            }
            if player.timeControlStatus != .playing {
                player.play()
            }
        }
    }
}
