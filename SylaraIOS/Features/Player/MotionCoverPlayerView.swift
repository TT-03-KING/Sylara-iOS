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

    /// 视频帧真正可显示前先把 AVPlayerLayer 压到透明，避免切回封面时
    /// 静态封面残留一帧；可显示后短过渡淡入。
    func observeReady(for view: MotionCoverPlayerView.PlayerView) {
        readinessObservation?.invalidate()
        let layer = view.playerLayer
        layer.opacity = layer.isReadyForDisplay ? 1 : 0
        readinessObservation = layer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { layer, _ in
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.22)
                layer.opacity = layer.isReadyForDisplay ? 1 : 0
                CATransaction.commit()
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
            player?.seek(to: .zero)
            player?.play()
        }
        player.play()
        return player
    }

    func resumeForAppBecameActive() {
        for player in players.values where player.timeControlStatus != .playing {
            player.play()
        }
    }
}
