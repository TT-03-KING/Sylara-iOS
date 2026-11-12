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
    /// True once the field has been tapped, so the home screen can be replaced
    /// even before the first character is typed.
    @State private var isSearchActive = false
    @FocusState private var isSearchFocused: Bool

    private var hasQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Every online song already in the library, by provider id. `@Query` keeps
    /// this current, so the "已加入" marks appear the moment a song is added.
    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    /// Search mode is on.
    private var showsSearch: Bool { isSearchActive || hasQuery }

    var body: some View {
        ZStack {
            if online.isEnabled {
                // Both states are kept alive and cross-faded. Swapping them as
                // two branches rebuilt the whole page, and the frame in between
                // — home gone, results not laid out yet — is the flash that met
                // the tap that opened the field.
                OnlineHomeView { homeSearchField }
                    .opacity(showsSearch ? 0 : 1)
                    .allowsHitTesting(!showsSearch)

                if showsSearch {
                    searchScreen
                        .transition(.opacity)
                }
            } else {
                EmptyStateView(
                    icon: "wifi.slash",
                    title: "在线功能还没开启",
                    message: "到「设置 › 在线音乐」打开开关，就能搜索和播放在线歌曲了。"
                )
            }
        }
        .animation(Motion.panel, value: showsSearch)
        // Hidden on purpose. A system search field can only live in the
        // navigation bar, and that bar reserved its full height even with no
        // title in it — which is the empty band that sat above the greeting.
        // The field is drawn inside the page instead.
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: searchText) { _, newValue in
            online.search(newValue)
        }
        .sheet(item: $playlistTarget) { track in
            OnlinePlaylistPickerSheet(track: track)
        }
    }

    // MARK: - 搜索框

    /// The field on the home screen. A button, not a text field: tapping it
    /// swaps this screen for `searchScreen`, whose real field takes focus. Using
    /// one field in two layouts would have meant two instances, and the one
    /// being replaced loses its keyboard mid-keystroke.
    private var homeSearchField: some View {
        Button {
            isSearchActive = true
        } label: {
            searchFieldChrome {
                Text("搜索在线歌曲")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Sp.gutter)
        .accessibilityLabel("搜索在线歌曲")
    }

    /// The field in search mode, pinned above the results.
    private var activeSearchField: some View {
        HStack(spacing: Sp.s) {
            searchFieldChrome {
                TextField("搜索在线歌曲", text: $searchText)
                    .focused($isSearchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { online.searchImmediately(searchText) }
                    .onAppear { isSearchFocused = true }

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        online.clear()
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索词")
                }
            }

            Button("取消") {
                cancelSearch()
            }
            .font(Ty.rowSubtitle)
        }
        .padding(.horizontal, Sp.gutter)
    }

    /// Shared shell so the home button and the real field look identical.
    private func searchFieldChrome<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: Sp.s) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(.horizontal, Sp.m)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: Rd.chip, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
        )
        .contentShape(Rectangle())
    }

    private func cancelSearch() {
        searchText = ""
        isSearchFocused = false
        isSearchActive = false
        online.clear()
    }

    // MARK: - 结果

    private var searchScreen: some View {
        VStack(spacing: 0) {
            activeSearchField
                .padding(.top, Sp.s)

            if online.tracks.isEmpty, online.isSearching {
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if online.tracks.isEmpty {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: online.hasSearched ? "没有找到相关歌曲" : "搜一首想听的歌",
                    message: online.hasSearched
                        ? "换个关键词试试，或者只输入歌手名。"
                        : "搜索结果可以直接播放，也可以加入资料库。"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultSummary
                resultList
            }
        }
    }

    /// What the navigation bar used to carry: how many tracks came back and the
    /// menu that acts on all of them.
    private var resultSummary: some View {
        HStack(spacing: Sp.s) {
            Text("找到 \(online.tracks.count) 首")
                .font(Ty.caption)
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)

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
        .padding(.horizontal, Sp.gutter)
        .padding(.top, Sp.m)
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
