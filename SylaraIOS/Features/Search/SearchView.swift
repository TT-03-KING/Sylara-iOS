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
    @State private var selection = OnlineTrackSelection()
    @State private var isBatchWorking = false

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
                    if hasQuery {
                        PageTitle(title: "搜索")
                    } else {
                        greetingTitle
                    }
                }
                if hasQuery, !online.tracks.isEmpty {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if selection.isActive {
                            Button("全选") {
                                selection.setAll(
                                    online.tracks,
                                    selected: selection.count != online.tracks.count
                                )
                            }
                            .font(.footnote.weight(.semibold))
                            .tint(.primary)
                        }

                        Button {
                            if selection.isActive { selection.end() } else { selection.isActive = true }
                        } label: {
                            Image(systemName: selection.isActive ? "checkmark.circle.fill" : "checkmark.circle")
                                .foregroundStyle(.primary)
                        }
                        .tint(.primary)
                        .accessibilityLabel(selection.isActive ? "完成选择" : "选择歌曲")
                    }
                }
            }
            // System-drawn search field, attached to the content exactly like
            // the 音乐 / 喜爱 / 歌单 tabs. (Hanging `.searchable` off a toolbar
            // item made the field disappear altogether on some devices.)
            .searchable(text: $searchText, prompt: "搜索在线歌曲")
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
        // The exclamation is added here rather than inside `greeting`: that
        // function answers "what time of day is it", the punctuation is how the
        // navigation bar chooses to say it.
        let sentence = copy.headline + "！" + (copy.subtitle.map { " " + $0 } ?? "")

        return VStack(spacing: 0) {
            Text(sentence)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .foregroundStyle(.primary)

            if online.session.isLoggedIn {
                HStack(spacing: Sp.xxs) {
                    // The session record is available before the home load
                    // returns, so the name does not briefly read as a stranger.
                    Text(
                        online.account?.displayName
                            ?? online.session.contentAccount?.displayName
                            ?? "网易云用户"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // The best membership that is signed in, not the content
                    // account's. The badge answers "can this app play a
                    // members-only song right now", and that is decided by the
                    // streaming account — the content account's tier showed
                    // "非会员" next to a bar that plays everything in full.
                    //
                    // Always shown, including the grey "VIP" for a setup with no
                    // membership: the chip is a place-marker as much as a state,
                    // and its absence read as "this build has no badge" rather
                    // than "you are not a member".
                    VipBadge(level: online.session.bestEntitlement)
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

    /// 搜索结果顶部的歌手卡片：头像 + 名字 + 两行简介，整块可点进歌手主页。
    private func artistCard(_ artist: OnlineArtist) -> some View {
        NavigationLink {
            ArtistDetailView(artist: artist)
        } label: {
            HStack(spacing: Sp.m) {
                RemoteAvatar(
                    urlString: artist.avatarURL?.absoluteString,
                    side: 56,
                    cornerRadius: 28
                )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Sp.xs) {
                        Text(artist.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(online.artistBrief ?? "查看歌手主页与热门歌曲")
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(Sp.m)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Sp.gutter)
        .padding(.bottom, Sp.s)
    }

    private var resultList: some View {
        // Resolved once for the whole page: the "already in library" set costs a
        // full pass over the library to build, so rebuilding it per row made a
        // long result page hitch while scrolling.
        let addedIDs = addedExternalIDs
        let currentExternalID = player.currentSong?.source == .online
            ? player.currentSong?.externalID
            : nil

        return ScrollView {
            LazyVStack(spacing: 0) {
                if let artist = online.artistMatch {
                    artistCard(artist)
                }
                ForEach(online.tracks) { track in
                    OnlineSelectableRow(
                        active: selection.isActive,
                        selected: selection.contains(track)
                    ) {
                        row(
                            track,
                            isAdded: addedIDs.contains(track.externalID),
                            isCurrent: currentExternalID == track.externalID
                        )
                    }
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
        // 浮层而不是 safeAreaInset：见 OnlineDailyView 里的说明（黑边来源）。
        .overlay(alignment: .bottom) {
            if selection.isActive {
                SelectionActionBar(
                    count: selection.count,
                    isWorking: isBatchWorking,
                    actions: [
                        SelectionAction(title: "喜爱", icon: "heart") {
                            runBatch { await OnlineBatchAdd.liked(selection.tracks, online: online, library: library) }
                        },
                        SelectionAction(title: "本地歌单", icon: "music.note.list") {
                            runBatch {
                                let songs = await OnlineBatchAdd.resolve(selection.tracks, online: online, library: library)
                                guard !songs.isEmpty else {
                                    library.notify("这些歌曲暂时无法加入歌单，请稍后再试")
                                    return
                                }
                                actions.sheet = .localPlaylist(songs)
                                selection.end()
                            }
                        },
                        SelectionAction(title: "在线歌单", icon: "cloud") {
                            let tracks = selection.tracks
                            actions.sheet = .onlinePlaylist(tracks)
                            selection.end()
                        }
                    ],
                    onCancel: { selection.end() }
                )
                .transition(.opacity)
            }
        }
    }

    /// 统一的批量动作包装：进度、结束清空都在一处。
    private func runBatch(_ body: @escaping () async -> Void) {
        guard !isBatchWorking else { return }
        isBatchWorking = true
        Task { @MainActor in
            await body()
            isBatchWorking = false
        }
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

    private func row(_ track: OnlineTrack, isAdded: Bool, isCurrent: Bool) -> some View {
        OnlineTrackRow(
            track: track,
            isAdded: isAdded,
            isCurrent: isCurrent
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if selection.isActive {
                selection.toggle(track)
            } else {
                play(track)
            }
        }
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
