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
    private var observers: [URL: NSObjectProtocol] = [:]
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
    func activate(url: URL) -> AVPlayer {
        attachedURLs.insert(url)
        let player = player(for: url)
        if player.timeControlStatus != .playing {
            if let item = player.currentItem {
                let durationSeconds = item.duration.seconds
                // 停在最后一帧时 play() 在 actionAtItemEnd = .none 下无效：
                // 先 seek 回开头（等 seek 完成）再播。
                if durationSeconds.isFinite, durationSeconds > 0,
                   player.currentTime().seconds >= durationSeconds - 0.05 {
                    player.seek(to: .zero) { _ in
                        player.play()
                    }
                    return player
                }
            }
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

    private func player(for url: URL) -> AVPlayer {
        if let player = players[url] {
            return player
        }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = false
        // 动态封面要“一直在播”：下拉锁屏/切后台时若让系统暂停（.pauses），
        // 回前台 AVPlayerLayer 需要重新起播到第 1 帧，那一瞬会露出底下的静态
        // 封面，就是用户看到的“闪一下”。改为 .continuesIfPossible 让时钟在
        // 后台继续走，回前台图层手上已有当前帧，无需重新起播。
        //
        // 代价只是这一个静音、720p、几秒循环的解码，且：
        // - isMuted = true + 素材无音轨，不占也不争抢主播放器的音频会话；
        // - preventsDisplaySleepDuringVideoPlayback = false，不阻止系统锁屏休眠；
        // - 只有 attachedURLs 里的播放器会被保留播放，离屏的一律 pause 释放资源。
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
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
        return player
    }

    /// 从后台/锁屏回来时，只恢复仍挂在图层上的播放器。
    ///
    /// player(for:) 已把后台策略设为 .continuesIfPossible：下拉锁屏期间播放器
    /// 时钟继续走，回前台时 AVPlayerLayer 手上就有当前帧，不必重新起播。此时
    /// 这里通常空转（timeControlStatus 仍是 .playing），正是“不闪一帧”的关键。
    /// 只有系统因资源紧张仍暂停了播放器时才补一次 play()。
    ///
    /// 视频源已是全关键帧，续播不需要从第 0 帧重解码；停在末尾时先 seek 回
    /// 开头再播，等待 seek 完成，避免 play() 抢在 seek 前把画面卡在中间帧。
    private func resumeAttachedPlayersIfNeeded() {
        for url in attachedURLs {
            guard let player = players[url] else { continue }
            if let item = player.currentItem {
                let durationSeconds = item.duration.seconds
                if durationSeconds.isFinite, durationSeconds > 0,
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
