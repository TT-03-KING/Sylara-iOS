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
    /// Shared with the long-press menu; see `OnlineTrackMenuItems`.
    @State private var actions = OnlineTrackActions()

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
                // The greeting sits in the title row, the way 「歌曲」 and 「喜爱」
                // sit in theirs: that is what keeps the top of this tab level
                // with the others. Below it the system search field keeps its
                // own row.
                //
                // No trailing menu on purpose: "全部加入资料库" resolved every
                // result silently and the songs never show up in the 音乐 tab
                // (online rows are filtered out there), so it read as a button
                // that does nothing. Per-song actions live in the row's
                // long-press menu.
                ToolbarItem(placement: .principal) {
                    Group {
                        if hasQuery {
                            PageTitle(title: "搜索")
                        } else {
                            greetingTitle
                        }
                    }
                    // Attached to a toolbar view, not to the whole content: on
                    // the content the drawer starts visible on some devices and
                    // is pulled down together with the refresh control. From the
                    // toolbar it starts hidden and is only revealed by a
                    // pull-down, matching the other tabs.
                    .searchable(
                        text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "搜索在线歌曲"
                    )
                }
            }
            .dismissesKeyboardOnInteraction()
            .onChange(of: searchText) { _, newValue in
                online.search(newValue)
            }
            // Signing out clears the service but not this view's own text. The
            // field then showed a query the page was no longer searching for.
            .onChange(of: online.query) { _, newValue in
                if newValue.isEmpty, !searchText.isEmpty {
                    searchText = ""
                }
            }
            .onSubmit(of: .search) {
                online.searchImmediately(searchText)
            }
            .onlineTrackSheets(actions)
    }

    /// Greeting plus account, sized for the navigation bar.
    private var greetingTitle: some View {
        let copy = OnlineHomeView.greeting(for: Date())
        let sentence = copy.headline + (copy.subtitle.map { " " + $0 } ?? "")

        return VStack(spacing: 0) {
            Text(sentence)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .foregroundStyle(.primary)

            if online.session.isLoggedIn {
                HStack(spacing: Sp.xxs) {
                    Text(online.account?.displayName ?? "网易云用户")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    // A grey marker for an ordinary account, gold only when
                    // the membership is active.
                    if online.account != nil {
                        VipBadge(level: online.account?.vipLevel ?? .none)
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 260)
        .accessibilityElement(children: .combine)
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
        .scrollDismissesKeyboard(.immediately)
    }

    @ViewBuilder
    private var footer: some View {
        if online.isLoadingMore {
            ProgressView()
                .padding(.vertical, Sp.l)
        } else if let message = online.errorMessage, !online.tracks.isEmpty {
            // A failed "load more" used to leave the list simply not growing.
            Button {
                online.loadMore()
            } label: {
                VStack(spacing: Sp.xxs) {
                    Text("加载更多失败，点此重试")
                        .font(Ty.caption)
                    Text(message)
                        .font(Ty.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, Sp.l)
            }
            .buttonStyle(.plain)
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
            OnlineTrackMenuItems(track: track, actions: actions)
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
}
