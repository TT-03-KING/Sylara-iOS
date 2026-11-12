import SwiftData
import SwiftUI

/// Online search, plus the account's own content when nothing is typed.
///
/// Kept as its own tab rather than folded into the library's search field: the
/// library search filters rows that already exist, this one asks a remote
/// service and can add rows that do not. Mixing them made "why does my search
/// show songs I never imported" the obvious question.
struct SearchView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var searchText = ""
    @State private var isAddingAll = false
    @State private var showsLogin = false

    private var hasQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Every online song already in the library, by provider id. `@Query` keeps
    /// this current, so the "已加入" marks appear the moment a song is added.
    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    var body: some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    PageTitle(title: "搜索")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if hasQuery, !online.tracks.isEmpty {
                        Menu {
                            Button {
                                addAll(thenPlay: true)
                            } label: {
                                Label("播放全部", systemImage: "play.circle")
                            }
                            Button {
                                addAll(thenPlay: false)
                            } label: {
                                Label("全部加入资料库", systemImage: "plus.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.primary)
                        }
                        .disabled(isAddingAll)
                        .accessibilityLabel("搜索结果操作")
                    }
                }
            }
            .searchable(text: $searchText, prompt: "搜索在线歌曲")
            .dismissesKeyboardOnInteraction()
            .onChange(of: searchText) { _, newValue in
                online.search(newValue)
            }
            .onSubmit(of: .search) {
                online.searchImmediately(searchText)
            }
            .sheet(isPresented: $showsLogin) {
                OnlineLoginSheet()
            }
    }

    @ViewBuilder
    private var content: some View {
        if !online.isEnabled {
            EmptyStateView(
                icon: "wifi.slash",
                title: "在线搜索还没开启",
                message: "到「设置 › 在线音乐」打开开关，就能在这里搜索在线歌曲了。"
            )
        } else if !hasQuery {
            homeContent
        } else if online.tracks.isEmpty, online.isSearching {
            ProgressView("正在搜索…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if online.tracks.isEmpty, let message = online.errorMessage {
            EmptyStateView(
                icon: "exclamationmark.triangle",
                title: "搜索失败",
                message: message,
                actionTitle: "重试",
                action: { online.searchImmediately(searchText) }
            )
        } else if online.tracks.isEmpty {
            EmptyStateView(
                icon: "magnifyingglass",
                title: online.hasSearched ? "没有找到相关歌曲" : "搜一首想听的歌",
                message: online.hasSearched
                    ? "换个关键词试试，或者只输入歌手名。"
                    : "搜索结果可以直接播放，也可以加入资料库。"
            )
        } else {
            resultList
        }
    }

    // MARK: - 首页

    private var homeContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Sp.xl) {
                if !online.session.isLoggedIn {
                    loginPrompt
                } else if online.isLoadingHome {
                    ProgressView("正在读取账号…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, Sp.xxxl)
                } else {
                    if let error = online.homeError {
                        Text(error)
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Sp.gutter)
                    }
                    if !online.dailyTracks.isEmpty {
                        dailySection
                    }
                    if !online.myPlaylists.isEmpty {
                        playlistsSection
                    }
                    if online.dailyTracks.isEmpty,
                       online.myPlaylists.isEmpty,
                       online.homeError == nil {
                        EmptyStateView(
                            icon: "music.note.list",
                            title: "账号里还没有内容",
                            message: "试试搜索一首歌，或者把常听的加进资料库。"
                        )
                    }
                }
            }
            .padding(.top, Sp.m)
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
        .refreshable { await online.loadHome(force: true) }
        .task { await online.loadHome() }
    }

    private var loginPrompt: some View {
        EmptyStateView(
            icon: "person.crop.circle.badge.questionmark",
            title: "登录后可用",
            message: "登录网易云音乐账号，这里会显示每日推荐和你的歌单。",
            actionTitle: "登录",
            action: { showsLogin = true }
        )
        .padding(.top, Sp.xxl)
    }

    private var dailySection: some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            sectionHeader("每日推荐", detail: "\(online.dailyTracks.count) 首")
            ForEach(online.dailyTracks.prefix(10)) { track in
                row(track)
            }
        }
    }

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("我的歌单", detail: "\(online.myPlaylists.count) 个")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Sp.m) {
                    ForEach(online.myPlaylists) { playlist in
                        NavigationLink {
                            OnlinePlaylistDetailView(playlist: playlist)
                        } label: {
                            PlaylistCard(playlist: playlist)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Sp.gutter)
            }
        }
    }

    private func sectionHeader(_ title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(Ty.sectionTitle)
            Spacer(minLength: Sp.s)
            if let detail {
                Text(detail)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Sp.gutter)
    }

    // MARK: - 搜索结果

    private var resultList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(online.tracks) { track in
                    row(track)
                        .onAppear { online.loadMoreIfNeeded(current: track) }
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
                footer
            }
            .padding(.top, Sp.s)
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var footer: some View {
        if online.isLoadingMore {
            ProgressView()
                .padding(.vertical, Sp.l)
        } else if !online.hasMore, online.tracks.count > 8 {
            Text("没有更多了")
                .font(Ty.caption)
                .foregroundStyle(.tertiary)
                .padding(.vertical, Sp.l)
        } else {
            Text("音源：\(online.providerName)")
                .font(Ty.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, Sp.m)
        }
    }

    private func row(_ track: OnlineTrack) -> some View {
        OnlineTrackRow(
            track: track,
            isAdded: addedExternalIDs.contains(track.externalID),
            isCurrent: player.currentSong?.source == .online
                && player.currentSong?.externalID == track.externalID
        )
        .contentShape(Rectangle())
        .onTapGesture { play(track) }
    }

    // MARK: - 操作

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            let resolved = await OnlinePlayback.resolve(
                [track],
                service: online,
                library: library,
                existing: songs
            )
            guard let song = resolved.first else { return }
            player.play(song: song, in: [song], title: "在线搜索")
        }
    }

    private func addAll(thenPlay: Bool) {
        guard !isAddingAll else { return }
        isAddingAll = true
        let tracks = online.tracks
        Task { @MainActor in
            defer { isAddingAll = false }
            let resolved = await OnlinePlayback.resolve(
                tracks,
                service: online,
                library: library,
                existing: songs
            )
            guard thenPlay, !resolved.isEmpty else { return }
            player.playAll(in: resolved, title: "在线搜索")
        }
    }
}

// MARK: - 歌单卡片

private struct PlaylistCard: View {
    let playlist: NeteasePlaylist

    var body: some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            RemoteArtwork(url: playlist.coverURL, side: 128, cornerRadius: Rd.card)
            Text(playlist.displayName)
                .font(Ty.rowSubtitle)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(width: 128, alignment: .leading)
            Text("\(playlist.trackCount) 首")
                .font(Ty.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(width: 128)
    }
}
