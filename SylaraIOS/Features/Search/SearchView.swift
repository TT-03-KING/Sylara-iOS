import SwiftData
import SwiftUI

/// The 在线 tab.
///
/// Two modes sharing one screen: nothing typed shows the account's shelf
/// (`OnlineHomeView` — greeting, daily recommendations, playlists), anything
/// typed replaces it with search results. A separate tab for each would have
/// given the app six tabs for one feature.
struct SearchView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var searchText = ""
    @State private var isAddingAll = false
    @State private var playlistTarget: OnlineTrack?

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
                // The home screen has no title of its own: the greeting is the
                // heading, and a "在线" label above it only added noise.
                if hasQuery {
                    ToolbarItem(placement: .principal) {
                        PageTitle(title: "搜索")
                    }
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
            .sheet(item: $playlistTarget) { track in
                OnlinePlaylistPickerSheet(track: track)
            }
    }

    @ViewBuilder
    private var content: some View {
        if !online.isEnabled {
            EmptyStateView(
                icon: "wifi.slash",
                title: "在线功能还没开启",
                message: "到「设置 › 在线音乐」打开开关，就能搜索和播放在线歌曲了。"
            )
        } else if !hasQuery {
            OnlineHomeView()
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
        .contextMenu {
            Button {
                playlistTarget = track
            } label: {
                Label("加入在线歌单", systemImage: "text.badge.plus")
            }
        }
    }

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            await OnlinePlayback.play(
                track,
                from: online.tracks,
                title: "在线搜索",
                service: online,
                library: library,
                player: player,
                existing: songs
            )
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
                existing: songs,
                announce: !thenPlay
            )
            guard thenPlay, !resolved.isEmpty else { return }
            player.playAll(in: resolved, title: "在线搜索")
        }
    }
}
