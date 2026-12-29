import CarPlay
import UIKit

/// 主 App（SwiftUI）与 CarPlay Scene（UIKit 按 Info.plist 实例化）之间的桥。
///
/// SwiftUI App 的服务实例存在 `@State` 里，CarPlay scene delegate 由系统直接
/// 创建、拿不到 `@Environment`，因此由 `SylaraApp.init()` 把引用注入这里。
/// 只持弱引用：车机断开、App 退出时不会延长服务生命周期。
@MainActor
final class CarPlayBridge {
    static let shared = CarPlayBridge()
    private(set) weak var player: AudioPlayerService?
    private(set) weak var library: LibraryStore?

    func configure(player: AudioPlayerService, library: LibraryStore) {
        self.player = player
        self.library = library
    }
}

/// CarPlay 音频 App 的场景代理：根界面是「我喜欢的音乐 / 播放队列」双 tab
/// 列表，点歌或正在播放时 push 系统 `CPNowPlayingTemplate.shared`，对齐
/// 网易云/Apple Music 的车机交互。
///
/// 按 Apple 约束，音频类 App 的 tabBar 根模板只允许列表和网格，Now Playing
/// 模板只能通过 `CPInterfaceController.pushTemplate` 呈现，不能作为 tab。
///
/// 播放/暂停/上下曲/进度/封面由 `NowPlayingService` 写入的
/// `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` 驱动，系统会自动同步到
/// `CPNowPlayingTemplate.shared`，这里不重复实现控件。
///
/// 注意：CarPlay 音频类 App 需要 Apple 授予的 `com.apple.developer.carplay-audio`
/// entitlement；SideStore 个人签名不含该权限，车机不会显示本 App，但手机端运行
/// 完全不受影响，日后换成有权限的签名即可直接启用。
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        self.interfaceController = interfaceController
        let bridge = CarPlayBridge.shared
        guard let player = bridge.player, let library = bridge.library else { return }

        let favorites = makeFavoritesTemplate(library: library)
        let queue = makeQueueTemplate(player: player)
        let tabBar = CPTabBarTemplate(templates: [favorites, queue])
        interfaceController.setRootTemplate(tabBar, animated: false, completion: nil)

        // 车机连上时已有歌在播，直接落到正在播放页；返回即可回到双 tab 列表。
        if player.currentSong != nil {
            interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: false)
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        self.interfaceController = nil
    }

    // MARK: - 模板构建

    private func makeFavoritesTemplate(library: LibraryStore) -> CPListTemplate {
        let songs: [Song] = Array(
            ((try? library.fetchSongs()) ?? []).filter(\.isFavorite).prefix(200)
        )
        let items = songs.map { song -> CPListItem in
            let item = CPListItem(text: song.title, detailText: song.displayArtist)
            item.setImage(ArtworkImageCache.shared.image(for: song))
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self, let player = CarPlayBridge.shared.player else {
                        completion()
                        return
                    }
                    player.play(song: song, in: songs, title: "我喜欢的音乐")
                    self.interfaceController?.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
                    completion()
                }
            }
            return item
        }
        let template = CPListTemplate(
            title: "我喜欢的音乐",
            sections: items.isEmpty ? [] : [CPListSection(items: items)]
        )
        template.tabSystemItem = UITabBarItem.SystemItem.favorites
        return template
    }

    private func makeQueueTemplate(player: AudioPlayerService) -> CPListTemplate {
        let items = player.queue.enumerated().map { index, song -> CPListItem in
            let item = CPListItem(text: song.title, detailText: song.displayArtist)
            item.setImage(ArtworkImageCache.shared.image(for: song))
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self, let player = CarPlayBridge.shared.player else {
                        completion()
                        return
                    }
                    player.playQueueIndex(index)
                    self.interfaceController?.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
                    completion()
                }
            }
            return item
        }
        let template = CPListTemplate(
            title: "播放队列",
            sections: items.isEmpty ? [] : [CPListSection(items: items)]
        )
        template.tabTitle = "播放队列"
        template.tabImage = UIImage(systemName: "list.bullet")
        return template
    }
}
