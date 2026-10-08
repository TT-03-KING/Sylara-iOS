import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @AppStorage("sylara.ios.selectedTab") private var selectedTab: AppTab = .library
    @State private var showsNowPlaying = false

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                LibraryView()
            }
            .tabItem {
                Label("音乐", systemImage: "music.note.house")
            }
            .tag(AppTab.library)

            NavigationStack {
                FavoritesView()
            }
            .tabItem {
                Label("喜爱", systemImage: "heart")
            }
            .tag(AppTab.favorites)

            NavigationStack {
                PlaylistsView()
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if player.hasCurrentSong, selectedTab != .settings {
                MiniPlayerView {
                    showsNowPlaying = true
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showsNowPlaying) {
            NowPlayingView()
        }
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
            }
        }
    }

    private var errorBinding: Binding<AppErrorPresentation?> {
        Binding(
            get: { library.errorPresentation },
            set: { library.errorPresentation = $0 }
        )
    }
}

enum AppTab: String, Hashable {
    case library
    case favorites
    case playlists
    case settings
}
