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
            // With a wallpaper on, the tab bar needs no system material of its
            // own: it was the milky strip at the bottom, and it flashed when the
            // appearance changed. On the system background the default bar stays.
            .toolbarBackground(
                settings.pageBackgroundStyle == .system ? .automatic : .hidden,
                for: .tabBar
            )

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
                player.refreshPlaybackState()
                // Coming back to the foreground is the moment a sidecar `.lrc`
                // the user just added, or an iCloud download that finished, can
                // change the answer for a song that previously had no lyrics.
                lyricsService.invalidateNegativeResults()
                player.refreshCurrentSong()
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
            MiniPlayerView {
                showsNowPlaying = true
            }
            .padding(.horizontal, CGFloat(settings.miniPlayerHorizontalInset))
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
