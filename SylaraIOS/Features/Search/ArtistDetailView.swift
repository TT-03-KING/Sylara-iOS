import SwiftUI

/// 歌手主页：大头像、名字、曲目/专辑数、简介，下面是热门歌曲。
///
/// 两个入口都会推到这一页：搜索结果顶部的歌手卡片，和播放页里点歌名/歌手那
/// 两行。通过名字进来时（播放页只知道歌手名）先搜歌手、命中后再拉详情；直接
/// 带 `OnlineArtist` 进来时省掉第一步。
struct ArtistDetailView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player

    /// 已知的歌手（搜索卡片路径），nil 表示只有一个名字（播放页路径）。
    private let seedArtist: OnlineArtist?
    private let fallbackName: String

    @State private var artist: OnlineArtist?
    @State private var brief: String?
    @State private var songCount: Int?
    @State private var albumCount: Int?
    @State private var tracks: [OnlineTrack] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var actions = OnlineTrackActions()

    init(artist: OnlineArtist) {
        self.seedArtist = artist
        self.fallbackName = artist.name
    }

    /// 只有歌手名时使用：先搜歌手再进详情，两步都容忍失败。
    init(artistName: String) {
        self.seedArtist = nil
        self.fallbackName = artistName
    }

    private var displayName: String {
        artist?.name ?? fallbackName
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                header
                if let errorMessage {
                    EmptyStateView(
                        icon: "exclamationmark.triangle",
                        title: "歌手信息读取失败",
                        message: errorMessage,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                } else {
                    songsSection
                }
            }
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
        .pageBackdrop(grouped: false)
        .onlineTrackSheets(actions)
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if artist == nil, let seed = seedArtist {
                artist = seed
            }
            await load()
        }
        .overlay(alignment: .bottom) {
            // 与在线列表一致：迷你播放条浮在上面，底部让出它的位置。
            Color.clear.frame(height: LayoutMetrics.miniPlayerTotalHeight)
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: Sp.m) {
            RemoteAvatar(urlString: artist?.avatarURL?.absoluteString, side: 240)
                .padding(.top, Sp.l)

            Text(displayName)
                .font(.title2.weight(.bold))
                .lineLimit(1)

            statLine

            Button {
                playAll()
            } label: {
                Label("播放热门歌曲", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, Sp.xl)
                    .padding(.vertical, Sp.s)
                    .background(Color.accentColor, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(tracks.isEmpty)

            if let brief, !brief.isEmpty {
                Text(brief)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .padding(.horizontal, Sp.playerGutter)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, Sp.m)
    }

    /// 「N 首歌曲 · M 张专辑」。数字没到时只显示歌手名下的占位空行，避免跳变。
    private var statLine: some View {
        HStack(spacing: Sp.xs) {
            if let songCount {
                Text("\(songCount) 首歌曲")
            }
            if songCount != nil, albumCount != nil {
                Text("·")
            }
            if let albumCount {
                Text("\(albumCount) 张专辑")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    // MARK: - 热门歌曲

    private var songsSection: some View {
        LazyVStack(spacing: 0) {
            HStack {
                Text("热门歌曲")
                    .font(Ty.sectionTitle)
                Spacer()
            }
            .padding(.horizontal, Sp.gutter)
            .padding(.vertical, Sp.s)

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Sp.xl)
            } else if tracks.isEmpty {
                Text("暂时没有拿到歌曲")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Sp.xl)
            } else {
                let addedIDs = Set(
                    (try? library.fetchSongs())?.compactMap { $0.source == .online ? $0.externalID : nil } ?? []
                )
                let currentExternalID = player.currentSong?.source == .online
                    ? player.currentSong?.externalID
                    : nil
                ForEach(tracks) { track in
                    OnlineTrackRow(
                        track: track,
                        isAdded: addedIDs.contains(track.externalID),
                        isCurrent: currentExternalID == track.externalID
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { play(track) }
                    .contextMenu {
                        OnlineTrackMenuItems(track: track, actions: actions)
                    }
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
            }
        }
    }

    // MARK: - 动作

    private func load() async {
        isLoading = true
        errorMessage = nil
        // 只有一个名字的路径：先搜歌手，命中才拉详情。
        if artist == nil {
            artist = try? await online.artistSearch(matching: fallbackName)
        }
        guard let artist else {
            isLoading = false
            if errorMessage == nil {
                errorMessage = "没有找到这位歌手"
            }
            return
        }
        if let page = await online.artistDetail(artist) {
            self.artist = page.artist
            brief = page.brief
            songCount = page.songCount
            albumCount = page.albumCount
            tracks = page.songs
        } else {
            errorMessage = "网络异常，稍后再试"
        }
        isLoading = false
    }

    private func playAll() {
        guard !tracks.isEmpty else { return }
        Task { @MainActor in
            await OnlinePlayback.play(
                tracks[0],
                from: tracks,
                title: displayName,
                service: online,
                library: library,
                player: player,
                existing: (try? library.fetchSongs()) ?? []
            )
        }
    }

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            await OnlinePlayback.play(
                track,
                from: tracks,
                title: displayName,
                service: online,
                library: library,
                player: player,
                existing: (try? library.fetchSongs()) ?? []
            )
        }
    }
}
