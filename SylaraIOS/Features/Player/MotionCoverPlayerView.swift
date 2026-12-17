import AVFoundation
import SwiftUI
import UIKit

/// 把本地缓存的动态封面（fragmented MP4）循环铺在播放页封面上。
struct MotionCoverPlayerView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        attach(to: view, url: url)
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        attach(to: uiView, url: url)
    }

    /// 不在 dismantle 里暂停/释放：封面切到歌词页再切回来时，播放器要沿用
    /// 同一个 AVPlayer，否则会从第 0 帧重新闪一遍。
    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        uiView.playerLayer.player = nil
    }

    private func attach(to view: PlayerView, url: URL) {
        let player = MotionCoverPlayerCache.shared.player(for: url)
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
            view.playerLayer.videoGravity = .resizeAspectFill
        }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

final class Coordinator {}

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
