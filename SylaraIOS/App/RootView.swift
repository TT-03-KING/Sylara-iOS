import SwiftUI

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @AppStorage("sylara.ios.selectedTab") private var selectedTab: AppTab = .library
    @State private var showsNowPlaying = false
    @State private var artworkBackground: UIImage?

    var body: some View {
        ZStack {
            if settings.appearance == .followArtwork {
                artworkBackdrop
                    .ignoresSafeArea()
            }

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
            if let message = library.noticeMessage {
                ToastView(message: message)
                    .padding(.top, Sp.m)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .animation(Motion.toast, value: library.noticeMessage != nil)
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        withAnimation(Motion.toast) {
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
        .task(id: followArtworkKey) {
            await loadArtworkBackdrop()
        }
    }

    /// The song whose cover drives the backdrop, or nil when the setting is off.
    private var followArtworkKey: String? {
        guard settings.appearance == .followArtwork,
              let song = player.currentSong else {
            return nil
        }
        return song.id.uuidString
    }

    /// The playing song's cover, blurred and sampled, as the app background.
    @ViewBuilder
    private var artworkBackdrop: some View {
        Group {
            if let artworkBackground {
                Image(uiImage: artworkBackground)
                    .resizable()
                    .scaledToFill()
                    .overlay {
                        // Keeps text legible over an arbitrary cover without
                        // flattening it into a single dark slab.
                        LinearGradient(
                            colors: [
                                .black.opacity(0.30),
                                .black.opacity(0.52),
                                .black.opacity(0.34)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
            } else {
                Color.black
            }
        }
    }

    private func loadArtworkBackdrop() async {
        guard settings.appearance == .followArtwork else {
            artworkBackground = nil
            return
        }
        guard let song = player.currentSong else {
            artworkBackground = nil
            return
        }
        let image = await ArtworkImageCache.shared.blurredImageAsync(for: song, maxSide: 480)
        guard !Task.isCancelled else { return }
        artworkBackground = image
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
    case favorites
    case playlists
    case settings
}
