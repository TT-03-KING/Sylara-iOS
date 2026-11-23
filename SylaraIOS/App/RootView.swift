import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(LyricsService.self) private var lyricsService
    /// Deliberately not `@AppStorage`: the app used to reopen on whatever tab was
    /// last visited, so a session that ended on 「在线」 started there again. The
    /// library is the home of the app, so every launch begins there; the choice
    /// still survives within a session.
    @State private var selectedTab: AppTab = .library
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
                NavigationStack {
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

                NavigationStack {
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

                NavigationStack {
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

                NavigationStack {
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

                NavigationStack {
                    SettingsView()
                }
                .tabItem {
                    Label("设置", systemImage: "slider.horizontal.3")
                }
                .tag(AppTab.settings)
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
    case settings
}
