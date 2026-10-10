import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @AppStorage("sylara.ios.selectedTab") private var selectedTab: AppTab = .library
    @Namespace private var nowPlayingArtworkNamespace
    @State private var showsNowPlaying = false

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                NavigationStack {
                    LibraryView()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    miniPlayer
                }
                .tabItem {
                    Label("音乐", systemImage: "music.note.house")
                }
                .tag(AppTab.library)

                NavigationStack {
                    FavoritesView()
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

            if showsNowPlaying {
                NowPlayingView(namespace: nowPlayingArtworkNamespace) {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                        showsNowPlaying = false
                    }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.88), value: showsNowPlaying)
        .overlay(alignment: .top) {
            if let message = library.noticeMessage {
                ToastView(message: message)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        withAnimation {
                            library.noticeMessage = nil
                        }
                    }
            }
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
                player.refreshPlaybackState()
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
            MiniPlayerView(namespace: nowPlayingArtworkNamespace) {
                showsNowPlaying = true
            }
            .opacity(showsNowPlaying ? 0 : 1)
            .padding(.horizontal, CGFloat(settings.miniPlayerHorizontalInset))
            .padding(.bottom, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

enum AppTab: String, Hashable {
    case library
    case favorites
    case playlists
    case settings
}
