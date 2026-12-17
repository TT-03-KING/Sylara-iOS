import AVFoundation
import SwiftUI
import UIKit

/// 把本地缓存的动态封面（fragmented MP4）循环铺在播放页封面上。
struct MotionCoverPlayerView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        attach(to: view, url: url, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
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
    /// 该 layer 是否已经成功出过帧。决定是否要走"淡入"动画。
    private var hasDisplayedFrame = false

    /// 视频帧真正可显示前先把 AVPlayerLayer 压到透明，避免切回封面时
    /// 静态封面残留一帧；可显示后短过渡淡入。
    ///
    /// 关键点：`isReadyForDisplay` 在回前台 / 下拉返回时会抖动
    /// （true → false → true）。原先每次回调都无条件设 opacity 并做 0.22s
    /// 动画，于是"回前台"那一帧被压成 0 再淡入，表现为封面闪一下。改为：
    /// 只有首次真正出帧才淡入；之后即便短暂变 false 也不动 opacity，
    /// 只在重新变 true 时确保它是 1（不做动画）。
    func observeReady(for view: MotionCoverPlayerView.PlayerView) {
        readinessObservation?.invalidate()
        let layer = view.playerLayer
        let readyAtAttach = layer.isReadyForDisplay
        hasDisplayedFrame = readyAtAttach
        layer.opacity = readyAtAttach ? 1 : 0
        readinessObservation = layer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async {
                guard let self else { return }
                if ready {
                    if self.hasDisplayedFrame {
                        // 已经出过帧（回前台/下拉返回的抖动）：保持不透明，不动画。
                        layer.opacity = 1
                    } else {
                        // 首次出帧：短过渡淡入。
                        self.hasDisplayedFrame = true
                        CATransaction.begin()
                        CATransaction.setAnimationDuration(0.22)
                        layer.opacity = 1
                        CATransaction.commit()
                    }
                } else if !self.hasDisplayedFrame {
                    // 还没出过帧：保持透明，让下面的静态封面垫住。
                    layer.opacity = 0
                }
                // 已出过帧后又短暂 false：刻意不处理，避免闪一下。
            }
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
                // 无法自行从头开始，动态封面看起来"卡住"。先回到开头再播。
                if durationSeconds.isFinite && durationSeconds > 0,
                   player.currentTime().seconds >= durationSeconds - 0.05 {
                    player.seek(to: .zero)
                }
            }
            if player.timeControlStatus != .playing {
                player.play()
            }
        }
    }
}
