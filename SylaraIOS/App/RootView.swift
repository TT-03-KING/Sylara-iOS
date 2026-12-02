import SwiftUI
import UIKit

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(LyricsService.self) private var lyricsService
    @Environment(OnlineMusicService.self) private var online
    /// Circular copy of the account avatar, for the 我的 tab icon. `nil` until
    /// loaded (or when signed out), which falls back to the system person icon.
    @State private var profileAvatar: UIImage?
    /// Launches on the 在线 tab: streaming is what the app is opened for most
    /// days; the library is one tap away and keeps its own order.
    @State private var selectedTab: AppTab = .search
    /// 每个 tab 自己的导航栈路径。切走再切回来时清空对应 tab 的路径——
    /// "在线搜完邓紫棋、切到歌单再切回在线，应该回到在线首页"。
    @State private var libraryPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var favoritesPath = NavigationPath()
    @State private var playlistsPath = NavigationPath()
    @State private var profilePath = NavigationPath()
    @State private var showsNowPlaying = false
    /// Geometry of the system tab bar, read live so the mini player can sit
    /// exactly as wide as it is.
    @State private var tabBarMetrics: TabBarMetrics?

    /// The mini player mirrors the tab bar: same width, rounded-rectangle
    /// outline, just a few points shorter. Both numbers come from the tab bar
    /// itself — a hard-coded inset drifts on iPad and on systems where the bar
    /// is edge to edge.
    private var miniPlayerInset: CGFloat {
        // The bar's frame includes a few points of padding around its visible
        // glass — comparing the two capsules on screen showed the player
        // overhanging the tab bar by roughly that much on each side. The
        // allowance keeps the two left and right edges flush.
        guard let metrics = tabBarMetrics else { return Sp.gutter }
        return min(28, max(16, metrics.inset + 4))
    }

    private var miniPlayerHeight: CGFloat {
        guard let metrics = tabBarMetrics else { return LayoutMetrics.miniPlayerHeight }
        // Noticeably shorter than the bar it sits above, and never so short that
        // the artwork has to shrink below a legible size.
        return min(54, max(42, metrics.height - 12))
    }

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                NavigationStack(path: $libraryPath) {
                    LibraryView()
                        .pageNavigationBar()
                        .background {
                            PageBackgroundLayer()
                        }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    Label("音乐", systemImage: "music.note.house")
                }
                .tag(AppTab.library)

                NavigationStack(path: $searchPath) {
                    SearchView()
                        .pageNavigationBar()
                        .background {
                            PageBackgroundLayer()
                        }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    Label("在线", systemImage: "globe")
                }
                .tag(AppTab.search)

                NavigationStack(path: $favoritesPath) {
                    FavoritesView()
                        .pageNavigationBar()
                        .background {
                            PageBackgroundLayer()
                        }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    Label("喜爱", systemImage: "heart")
                }
                .tag(AppTab.favorites)

                NavigationStack(path: $playlistsPath) {
                    PlaylistsView()
                        .pageNavigationBar()
                        .background {
                            PageBackgroundLayer()
                        }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    Label("歌单", systemImage: "rectangle.stack")
                }
                .tag(AppTab.playlists)

                NavigationStack(path: $profilePath) {
                    // The page paints its own copy of the background; a second
                    // one here would draw the wallpaper twice.
                    ProfileTabView()
                        .pageNavigationBar()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    // The conditional wraps the whole `Label`, not just its
                    // icon: a `Label` whose icon is a `_ConditionalContent` is
                    // not recognised as a tab image and falls back to a
                    // placeholder.
                    if let profileAvatar {
                        Label {
                            Text("我的")
                        } icon: {
                            Image(uiImage: profileAvatar)
                                .renderingMode(.original)
                        }
                    } else {
                        Label("我的", systemImage: "person.crop.circle")
                    }
                }
                .tag(AppTab.profile)
            }
            // The bar's own background is handled by `TabBarMetricsProbe`, which
            // gives it the same frosted glass as the mini player. SwiftUI's
            // `.toolbarBackground` cannot express a material, and hiding the
            // background here used to win over any appearance set on the bar.

            if showsNowPlaying {
                NowPlayingView {
                    withAnimation(Motion.sheet) {
                        showsNowPlaying = false
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        // Measures the tab bar the app is actually running with, and dresses it
        // in the same material as the mini player. The probe is inert; it only
        // reads the bar's frame and sets its appearance.
        //
        // 材质跟随播放条当前的档位：磨砂 → 同款 ultraThin 模糊；液态玻璃 →
        // 系统默认底（iOS 26 上那本身就是液态玻璃）。这样无论有没有壁纸、
        // 什么系统版本，导航条和播放条始终是同一种材质。
        .background {
            TabBarMetricsProbe(
                frosted: !(settings.miniPlayerMaterial == .liquidGlass
                    && PlayerPanelMaterial.supportsLiquidGlass)
            ) { metrics in
                tabBarMetrics = metrics
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
        }
        // The animation is scoped to the player overlay rather than the whole
        // ZStack, which used to put the TabView into the same transaction.
        .animation(Motion.sheet, value: showsNowPlaying)
        // 切到哪个 tab，就把那个 tab 的导航栈清回根页面。之前栈会一直留着，
        // "在线搜完歌、切去歌单再回来"停在了搜索页而不是在线首页。
        // 每次切 tab 都把所有栈清回根页面。只清目标 tab 的路径在真机上偶尔
        // 不生效（到达时清的是刚变空的栈），全清没有歧义——留在中间页的
        // 场景（"在线搜完邓紫棋、切去歌单再回来"）从此都落在首页。
        .onChange(of: selectedTab) { _, _ in
            libraryPath = NavigationPath()
            searchPath = NavigationPath()
            favoritesPath = NavigationPath()
            playlistsPath = NavigationPath()
            profilePath = NavigationPath()
        }
        .overlay(alignment: .top) {
            if let notice = library.notice {
                ToastView(message: notice.text)
                    .padding(.top, Sp.m)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    // Keyed on the notice's own id, so a repeated message gets a
                    // fresh timer instead of inheriting the previous one.
                    .task(id: notice.id) {
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation(Motion.toast) {
                            library.dismissNotice(token: notice.token)
                        }
                    }
            }
        }
        // Scoped to the toast instead of living inside the overlay, so it also
        // animates the dismissal and never joins a parent transaction.
        .animation(Motion.toast, value: library.notice?.id)
        .task(id: online.contentAccount?.avatarURLString) {
            await loadProfileAvatar(urlString: online.contentAccount?.avatarURLString)
        }
        .alert(item: errorBinding) { error in
            Alert(
                title: Text(error.title),
                message: Text(error.message),
                dismissButton: .default(Text("知道了"))
            )
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                player.persistCurrentState()
            } else {
                // Re-anchors the position and re-syncs the lyric state to the
                // song that is actually playing — the queue keeps moving while
                // the app is away, so both can belong to a previous track by the
                // time the first frame is drawn.
                player.refreshPlaybackState()
                // Coming back to the foreground is the moment a sidecar `.lrc`
                // the user just added, or an iCloud download that finished, can
                // change the answer for a song that previously had no lyrics.
                // The reload itself is part of the resync above.
                lyricsService.invalidateNegativeResults()
                // 新的一天换壁纸。只在这里做：设置页自己会做，但用户可能一整天
                // 都不打开那页。
                Task { @MainActor in
                    await WallpaperAlbumService.exportTodayIfNeeded(settings: settings)
                }
            }
        }
    }

    private var errorBinding: Binding<AppErrorPresentation?> {
        Binding(
            get: { library.errorPresentation },
            set: { library.errorPresentation = $0 }
        )
    }

    /// Builds the circular tab icon from the shared avatar cache. Rendered as an
    /// `alwaysOriginal` image so the tab bar shows the picture instead of a
    /// monochrome template.
    private func loadProfileAvatar(urlString: String?) async {
        guard let urlString, let url = URL(string: urlString)?.upgradedToHTTPS else {
            profileAvatar = nil
            return
        }
        if let cached = RemoteAvatarCache.shared.cached(for: urlString) {
            profileAvatar = Self.circular(cached)
            return
        }
        guard let image = await RemoteAvatarCache.shared.load(url: url) else { return }
        profileAvatar = Self.circular(image)
    }

    /// Builds the tab icon at the size the bar actually draws it.
    ///
    /// The image used to be rendered at 60 pt and then handed to the tab bar,
    /// which drew it at its own size *and* applied the accent tint — the fifth
    /// item came out as an oversized red disc. A 25 pt, `.alwaysOriginal` copy
    /// keeps the picture and leaves it the same weight as the other four
    /// symbols.
    private static func circular(_ image: UIImage) -> UIImage {
        // A little larger than a symbol's 25 pt optical box: a photo in a circle
        // reads smaller than a glyph at the same size, and the bar has room for
        // it without touching its neighbours.
        let side: CGFloat = 28
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).addClip()
            let ratio = max(side / image.size.width, side / image.size.height)
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(
                x: (side - drawSize.width) / 2,
                y: (side - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            ))
        }
        return rendered.withRenderingMode(.alwaysOriginal)
    }

    @ViewBuilder
    private var miniPlayer: some View {
        if player.hasCurrentSong {
            MiniPlayerView(barHeight: miniPlayerHeight) {
                showsNowPlaying = true
            }
            .padding(.horizontal, miniPlayerInset)
            .padding(.bottom, LayoutMetrics.miniPlayerBottomPadding)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

enum AppTab: String, Hashable {
    case library
    case search
    case favorites
    case playlists
    /// 我的 — the account homepage. Replaces the old 设置 tab; Settings is
    /// reached from this page's gear, so the bar stays at five items.
    case profile
}
