import AVFoundation
import SwiftUI
import UIKit

/// 把本地缓存的动态封面（fragmented MP4）循环铺在播放页封面上。
///
/// 这里不再用 `isReadyForDisplay` 的 KVO 去切换静态/动态可见性：封面层
/// 永远保留在静态封面**上方**，图层只要还有画面就自然盖住下面；万一某一帧
/// 图层真的为空，露出的是同一张静态封面而不是页面背景。可以闪的窗口被
/// 压到只剩“视频本身解码不出帧”，而兜底视频已经转成全关键帧，不再触发。
struct MotionCoverPlayerView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {}

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        attach(to: view, url: url)
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        attach(to: uiView, url: url)
    }

    /// 封面视图离屏（切到歌词页、关播放页）时暂停该播放器并解除图层：
    /// 播放器保留在缓存里，下次挂回同一 layer 从当前位置直接续播，不会从
    /// 第 0 帧重新来一遍；也不会让离开页面的旧播放器一直解码抢占资源。
    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        uiView.playerLayer.player = nil
        MotionCoverPlayerCache.shared.deactivate(url: uiView.currentURL)
        uiView.currentURL = nil
    }

    private func attach(to view: PlayerView, url: URL) {
        // AVPlayerLayer 所在的 UIView 默认会吞掉触摸；SwiftUI 的
        // .allowsHitTesting(false) 对 representable 底层 UIView 不保证传导，
        // 动态封面因此盖住了"点封面进歌词"的手势。在 UIKit 层直接关掉交互。
        view.isUserInteractionEnabled = false
        if view.currentURL != url || view.playerLayer.player == nil {
            if let previous = view.currentURL, previous != url {
                MotionCoverPlayerCache.shared.deactivate(url: previous)
            }
            let player = MotionCoverPlayerCache.shared.activate(url: url)
            view.playerLayer.player = player
            view.playerLayer.videoGravity = .resizeAspectFill
            view.currentURL = url
        }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var currentURL: URL?
    }
}

/// 播放页的动态封面播放器缓存（一个 URL 一个 AVPlayer）。
@MainActor
final class MotionCoverPlayerCache {
    static let shared = MotionCoverPlayerCache()

    private var players: [URL: AVPlayer] = [:]
    /// 每个 URL 的 looper（保活引用，释放会让循环停止）。
    private var loopers: [URL: AVPlayerLooper] = [:]
    /// 当前真正挂在某个 AVPlayerLayer 上的 URL。回前台只恢复这些；离开页面
    /// 的播放器保持暂停，不再让历史封面持续解码、抢会话。
    private var attachedURLs: Set<URL> = []

    private init() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeAttachedPlayersIfNeeded() }
        }
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeAttachedPlayersIfNeeded() }
        }
    }

    /// 挂上图层时调用：返回该 URL 的播放器并确保它在播。
    ///
    /// AVPlayerLooper 无缝循环，播放器永远不会停在末尾，activate 只需要补
    /// play()（离屏时被 pause 过的场景）。
    func activate(url: URL) -> AVPlayer {
        attachedURLs.insert(url)
        let player = player(for: url)
        if player.timeControlStatus != .playing {
            player.play()
        }
        return player
    }

    /// 卸下图层时调用：暂停并保留当前位置，不销毁播放器。
    func deactivate(url: URL?) {
        guard let url else { return }
        attachedURLs.remove(url)
        players[url]?.pause()
    }

    private func player(for url: URL) -> AVQueuePlayer {
        if let player = players[url] as? AVQueuePlayer {
            return player
        }
        // 无缝循环：AVPlayerLooper 在 player 内部循环（template item 复制入队），
        // 不经过“播完 → DidPlayToEndTime → seek(0) → play()”这条路径。旧方案在
        // 视频停到末尾附近时（3~4 秒循环 + 锁屏待机，命中率很高），回前台会触发
        // seek(0)+play() 的空窗，露出一帧静态封面——实测正是闪帧回归的根源。
        let template = AVPlayerItem(url: url)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = false
        // 封面只是画面装饰：进后台允许系统暂停视频渲染，绝不让它为了“保活”
        // 去占用/争抢主播放器的音频会话。
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.actionAtItemEnd = .none
        loopers[url] = AVPlayerLooper(player: player, templateItem: template)
        players[url] = player
        return player
    }

    /// 从后台/锁屏回来时，只恢复仍挂在图层上的播放器。
    ///
    /// AVPlayerLooper 无缝循环保证播放器永远不在末尾空转：回前台只需要补
    /// play()（且通常连这一步都不需要——.continuesIfPossible 让时钟在后台
    /// 继续走，图层手上已有当前帧，这正是“不闪一帧”的关键）。
    private func resumeAttachedPlayersIfNeeded() {
        for url in attachedURLs {
            guard let player = players[url] else { continue }
            if player.timeControlStatus != .playing {
                player.play()
            }
        }
    }
}
