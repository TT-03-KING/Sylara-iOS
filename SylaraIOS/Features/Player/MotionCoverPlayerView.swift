import AVFoundation
import SwiftUI
import UIKit

/// 把本地缓存的动态封面（fragmented MP4）循环铺在播放页封面上。
struct MotionCoverPlayerView: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .none
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        context.coordinator.observe(item: item, player: player)
        player.play()
        return view
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        if context.coordinator.url != url {
            let item = AVPlayerItem(url: url)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .none
            uiView.playerLayer.player = player
            uiView.playerLayer.videoGravity = .resizeAspectFill
            context.coordinator.observe(item: item, player: player)
            player.play()
        }
    }

    static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
        coordinator.stop()
        uiView.playerLayer.player?.pause()
        uiView.playerLayer.player = nil
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator {
        var url: URL?
        private var observer: NSObjectProtocol?

        func observe(item: AVPlayerItem, player: AVPlayer) {
            stop()
            url = (item.asset as? AVURLAsset)?.url
            observer = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak player] _ in
                player?.seek(to: .zero)
                player?.play()
            }
        }

        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
    }
}
