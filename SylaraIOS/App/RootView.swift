import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @AppStorage("sylara.ios.selectedTab") private var selectedTab: AppTab = .library
    @State private var showsNowPlaying = false

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                NavigationStack {
                    LibraryView()
                }
                .toolbar(.hidden, for: .tabBar)
                .tabItem {
                    Label("音乐", systemImage: "music.note.house")
                }
                .tag(AppTab.library)

                NavigationStack {
                    FavoritesView()
                }
                .toolbar(.hidden, for: .tabBar)
                .tabItem {
                    Label("喜爱", systemImage: "heart")
                }
                .tag(AppTab.favorites)

                NavigationStack {
                    PlaylistsView()
                }
                .toolbar(.hidden, for: .tabBar)
                .tabItem {
                    Label("歌单", systemImage: "rectangle.stack")
                }
                .tag(AppTab.playlists)

                NavigationStack {
                    SettingsView()
                }
                .toolbar(.hidden, for: .tabBar)
                .tabItem {
                    Label("设置", systemImage: "slider.horizontal.3")
                }
                .tag(AppTab.settings)
            }

            if showsNowPlaying {
                NowPlayingView {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                        showsNowPlaying = false
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.88), value: showsNowPlaying)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar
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

    @ViewBuilder
    private var miniPlayer: some View {
        if player.hasCurrentSong {
            MiniPlayerView {
                showsNowPlaying = true
            }
            .padding(.bottom, 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            miniPlayer

            HStack(spacing: 0) {
                tabButton(.library, title: "音乐", systemImage: "music.note.house")
                tabButton(.favorites, title: "喜爱", systemImage: "heart")
                tabButton(.playlists, title: "歌单", systemImage: "rectangle.stack")
                tabButton(.settings, title: "设置", systemImage: "slider.horizontal.3")
            }
            .padding(.top, player.hasCurrentSong ? 4 : 8)
            .padding(.bottom, 6)
        }
        .padding(.horizontal, CGFloat(settings.miniPlayerHorizontalInset))
        .background(.ultraThinMaterial)
    }

    private func tabButton(_ tab: AppTab, title: String, systemImage: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

enum AppTab: String, Hashable {
    case library
    case favorites
    case playlists
    case settings
}
