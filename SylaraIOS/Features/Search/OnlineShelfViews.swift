import SwiftData
import SwiftUI
import WebKit

// MARK: - 通用货架组件

/// 横向货架：标题 + 一排可横向滚动的卡片。
struct OnlineHorizontalShelf<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            HStack(alignment: .firstTextBaseline, spacing: Sp.s) {
                Text(title)
                    .font(Ty.sectionTitle)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Sp.gutter)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: Sp.m) {
                    content()
                }
                .padding(.horizontal, Sp.gutter)
            }
        }
    }
}

/// 货架上的封面卡：方图 + 两行标题 + 可选副标题。
struct OnlineShelfCard: View {
    let artworkURL: URL?
    let title: String
    var subtitle: String? = nil
    var side: CGFloat = 116

    var body: some View {
        VStack(alignment: .center, spacing: Sp.xs) {
            RemoteArtworkFill(url: artworkURL, cornerRadius: Rd.card, symbolSize: 20)
                .frame(width: side, height: side)
            Text(title)
                .font(Ty.rowSubtitle)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: side, alignment: .center)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: side, alignment: .center)
            }
        }
        .frame(width: side, alignment: .center)
    }
}

/// 顶部 Banner 轮播。公开接口返回的图片可能为空，空时直接隐藏整块。
struct OnlineBannerCarousel: View {
    let banners: [OnlineBanner]

    @State private var page = 0
    @State private var webTarget: IdentifiableURL?
    @State private var playlistTarget: NeteasePlaylist?

    var body: some View {
        if !banners.isEmpty {
            TabView(selection: $page) {
                ForEach(banners.indices, id: \.self) { index in
                    bannerView(banners[index])
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .automatic))
            .frame(height: 156)
            .clipShape(RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
            .padding(.horizontal, Sp.gutter)
            .sheet(item: $webTarget) { target in
                OnlineWebViewSheet(url: target.url)
            }
            .navigationDestination(item: $playlistTarget) { playlist in
                OnlinePlaylistDetailView(playlist: playlist)
            }
        }
    }

    private func openTarget(_ banner: OnlineBanner) {
        if banner.targetType == 1000, let id = banner.targetID, Int(id) != nil {
            playlistTarget = NeteasePlaylist(
                id: id,
                name: banner.title.isEmpty ? "推荐歌单" : banner.title,
                coverURL: banner.imageURL,
                trackCount: 0,
                creatorID: 0,
                isOwned: false
            )
        } else if let url = banner.targetURL {
            webTarget = IdentifiableURL(url: url)
        }
    }

    @ViewBuilder
    private func bannerView(_ banner: OnlineBanner) -> some View {
        let content = ZStack(alignment: .bottomLeading) {
            AsyncImage(url: banner.imageURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.65), Color.accentColor.opacity(0.25)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            LinearGradient(
                colors: [.clear, .black.opacity(0.55)],
                startPoint: .center,
                endPoint: .bottom
            )
            if !banner.title.isEmpty {
                Text(banner.title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(.horizontal, Sp.m)
                    .padding(.bottom, Sp.m)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()

        Button {
            openTarget(banner)
        } label: { content }
        .buttonStyle(.plain)
    }
}

private struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// 站内打开 Banner / 活动网页，不再跳出 Safari。
///
/// 活动页里“收听专辑/歌单/单曲”通常会跳 `orpheus://...`。这里拦截这些
/// 跳转，改用 App 内部详情页或直接播放，不让网易云音乐 App 接管。
struct OnlineWebViewSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var playlistTarget: NeteasePlaylist?
    @State private var albumTarget: OnlineAlbumSummary?
    @State private var songToPlay: OnlineTrack?

    var body: some View {
        NavigationStack {
            OnlineWebView(
                url: url,
                onOpenPlaylist: { id in
                    playlistTarget = NeteasePlaylist(
                        id: id,
                        name: "推荐歌单",
                        coverURL: nil,
                        trackCount: 0,
                        creatorID: 0,
                        isOwned: false
                    )
                },
                onOpenAlbum: { id in
                    albumTarget = OnlineAlbumSummary(
                        id: id,
                        name: "推荐专辑",
                        artist: "",
                        coverURL: nil,
                        trackCount: 0
                    )
                },
                onOpenSong: { id in
                    Task { @MainActor in
                        songToPlay = try? await online.track(externalID: id)
                        if songToPlay == nil {
                            AppLog.log("Activity song target not found: \(id)")
                        }
                    }
                }
            )
            .ignoresSafeArea(.container, edges: .bottom)
            .navigationTitle("活动")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .navigationDestination(item: $playlistTarget) { playlist in
                OnlinePlaylistDetailView(playlist: playlist)
            }
            .navigationDestination(item: $albumTarget) { album in
                OnlineAlbumDetailView(album: album)
            }
            .task(id: songToPlay?.id) {
                guard let song = songToPlay else { return }
                songToPlay = nil
                await OnlinePlayback.play(
                    song,
                    from: [song],
                    title: song.title,
                    service: online,
                    library: library,
                    player: player,
                    existing: songs
                )
            }
        }
    }
}

private struct OnlineWebView: UIViewRepresentable {
    let url: URL
    let onOpenPlaylist: (String) -> Void
    let onOpenAlbum: (String) -> Void
    let onOpenSong: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        context.coordinator.parent = self
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: OnlineWebView?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                  let action = Self.target(for: url) else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            guard let parent else { return }
            Task { @MainActor in
                switch action {
                case .playlist(let id): parent.onOpenPlaylist(id)
                case .album(let id): parent.onOpenAlbum(id)
                case .song(let id): parent.onOpenSong(id)
                }
            }
        }

        private enum Target {
            case playlist(String)
            case album(String)
            case song(String)
        }

        private static func target(for url: URL) -> Target? {
            // 网易云 App 自己的 deep link。
            if url.scheme?.lowercased() == "orpheus" {
                let kind = url.host?.lowercased() ?? ""
                let id = url.pathComponents.dropFirst().first
                guard let id else { return nil }
                switch kind {
                case "playlist": return .playlist(id)
                case "album": return .album(id)
                case "song": return .song(id)
                default: return nil
                }
            }

            // Web 端链接：/song?id=、/album?id=、/playlist?id=。
            guard let host = url.host?.lowercased(), host.contains("music.163.com"),
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "id" })?.value else { return nil }
            let path = url.path.lowercased()
            if path.contains("/song") { return .song(id) }
            if path.contains("/album") { return .album(id) }
            if path.contains("/playlist") { return .playlist(id) }
            return nil
        }
    }
}


// MARK: - 专辑详情

struct OnlineAlbumDetailView: View {
    let album: OnlineAlbumSummary

    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var tracks: [OnlineTrack] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    var body: some View {
        Group {
            if isLoading, tracks.isEmpty {
                ProgressView("正在读取专辑…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, tracks.isEmpty {
                EmptyStateView(
                    icon: "exclamationmark.triangle",
                    title: "专辑读取失败",
                    message: errorMessage,
                    actionTitle: "重试",
                    action: { Task { await load(force: true) } }
                )
            } else if tracks.isEmpty {
                EmptyStateView(
                    icon: "opticaldisc",
                    title: "这张专辑暂时没有可播放的歌曲",
                    message: "可以换一张专辑看看。"
                )
            } else {
                list
            }
        }
        .pageBackdrop(grouped: false)
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var list: some View {
        let addedIDs = addedExternalIDs
        let currentExternalID = player.currentSong?.source == .online
            ? player.currentSong?.externalID
            : nil
        return ScrollView {
            LazyVStack(spacing: 0) {
                HStack(alignment: .top, spacing: Sp.m) {
                    RemoteArtwork(url: album.coverURL, side: 96)
                    VStack(alignment: .center, spacing: Sp.xs) {
                        Text(album.name)
                            .font(Ty.rowTitle)
                            .lineLimit(2)
                        Text(album.artist)
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if album.trackCount > 0 {
                            Text("\(album.trackCount) 首")
                                .font(Ty.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Sp.gutter)
                .padding(.vertical, Sp.m)
                Divider()
                    .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                ForEach(tracks) { track in
                    Button {
                        play(track)
                    } label: {
                        OnlineTrackRow(
                            track: track,
                            isAdded: addedIDs.contains(track.externalID),
                            isCurrent: currentExternalID == track.externalID
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
            }
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
    }

    private func load(force: Bool = false) async {
        if !force, !tracks.isEmpty { return }
        isLoading = true
        errorMessage = nil
        do {
            tracks = try await online.albumTracks(album)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            await OnlinePlayback.play(
                track,
                from: tracks,
                title: album.name,
                service: online,
                library: library,
                player: player,
                existing: songs
            )
        }
    }
}

// MARK: - 分类歌单

struct OnlineCategoryView: View {
    let category: String

    @Environment(OnlineMusicService.self) private var online
    @State private var playlists: [NeteasePlaylist] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: Sp.m),
        count: 3
    )

    var body: some View {
        Group {
            if isLoading, playlists.isEmpty {
                ProgressView("正在读取歌单…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage, playlists.isEmpty {
                EmptyStateView(
                    icon: "exclamationmark.triangle",
                    title: "歌单读取失败",
                    message: errorMessage,
                    actionTitle: "重试",
                    action: { Task { await load(force: true) } }
                )
            } else if playlists.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "这个分类暂时没有歌单",
                    message: "换一个分类看看吧。"
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: Sp.l) {
                        ForEach(playlists) { playlist in
                            NavigationLink {
                                OnlinePlaylistDetailView(playlist: playlist)
                            } label: {
                                OnlineGridCard(
                                    artworkURL: playlist.coverURL,
                                    title: playlist.displayName
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Sp.gutter)
                    .padding(.vertical, Sp.m)
                }
                .scrollIndicators(.hidden)
            }
        }
        .pageBackdrop(grouped: false)
        .navigationTitle(category)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load(force: Bool = false) async {
        if !force, !playlists.isEmpty { return }
        isLoading = true
        errorMessage = nil
        do {
            playlists = try await online.categoryPlaylists(category)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

/// 分类入口卡片：点击进入对应分类歌单。
struct OnlineCategoryTile: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: Sp.xs) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            Text(title)
                .font(Ty.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, Sp.m)
        .padding(.vertical, Sp.s)
        .background(
            Capsule().fill(Color(uiColor: .secondarySystemFill))
        )
    }
}

/// 首页的分类入口列表。用固定表，接口分类名与网易云歌单广场保持一致。
struct OnlineHomeCategory: Identifiable {
    let title: String
    let icon: String
    var id: String { title }
}

enum OnlineHomeCategories {
    static let all: [OnlineHomeCategory] = [
        OnlineHomeCategory(title: "华语", icon: "music.mic"),
        OnlineHomeCategory(title: "流行", icon: "waveform"),
        OnlineHomeCategory(title: "摇滚", icon: "guitars"),
        OnlineHomeCategory(title: "民谣", icon: "music.note"),
        OnlineHomeCategory(title: "电子", icon: "bolt"),
        OnlineHomeCategory(title: "说唱", icon: "rhythm"),
        OnlineHomeCategory(title: "轻音乐", icon: "leaf"),
        OnlineHomeCategory(title: "爵士", icon: "pianokeys")
    ]
}
