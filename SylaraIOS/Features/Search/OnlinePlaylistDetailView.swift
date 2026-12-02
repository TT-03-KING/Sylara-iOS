import SwiftData
import SwiftUI

/// The tracks of one online playlist.
///
/// Read-only on purpose. The app can play these and copy them into the library,
/// but it does not pretend to edit a playlist that lives on someone's account:
/// adding or removing tracks remotely needs a write-signed request, and a
/// half-working editor is worse than none.
struct OnlinePlaylistDetailView: View {
    let playlist: NeteasePlaylist

    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var tracks: [OnlineTrack] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    /// Backs the long-press menu's sheets.
    @State private var actions = OnlineTrackActions()
    /// A failed write, kept apart from `errorMessage` so a failed removal does
    /// not replace the whole list with an error screen.
    @State private var actionError: String?

    /// Set once this screen has its own copy. Until then the session cache is
    /// used, so a playlist opened a second time is drawn on the first frame
    /// instead of showing a spinner for a beat.
    @State private var hasLoaded = false
    @State private var selection = OnlineTrackSelection()
    @State private var isBatchWorking = false

    /// What the screen draws. After the first load it is `tracks` alone —
    /// falling back to the cache then would resurrect tracks the user just
    /// removed, for as long as the delete request is in flight.
    private var displayedTracks: [OnlineTrack] {
        if hasLoaded { return tracks }
        return online.cachedPlaylistTracks(for: playlist.id) ?? []
    }

    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    var body: some View {
        Group {
            // Only a cold list gets the spinner: with a session cache hit there is
        // something to draw immediately.
        if isLoading, displayedTracks.isEmpty {
                ProgressView("正在读取歌单…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                EmptyStateView(
                    icon: "exclamationmark.triangle",
                    title: "歌单读取失败",
                    message: errorMessage,
                    actionTitle: "重试",
                    action: { Task { await load(force: true) } }
                )
            } else if displayedTracks.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "这个歌单是空的",
                    message: "歌单里还没有可以播放的曲目。"
                )
            } else {
                list
            }
        }
        // Pushed screens sit above the root page and therefore above its
        // background; this one paints its own copy. It was plain white.
        .pageBackdrop(grouped: false)
        .onlineTrackSheets(actions)
        .navigationTitle(playlist.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !displayedTracks.isEmpty {
                    if selection.isActive {
                        Button("全选") {
                            selection.setAll(
                                displayedTracks,
                                selected: selection.count != displayedTracks.count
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
        .task { await load() }
        .alert(
            "操作失败",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private var list: some View {
        // Everything a row needs is resolved **once per body**, not once per row.
        //
        // `addedExternalIDs` rebuilds a set over the entire library, and
        // `isCurrent` reads an observed player property. Doing that inside the
        // row closure meant a 300-track playlist against a 1000-song library
        // built 300 sets (300k comparisons, 300 allocations) and registered 300
        // observations per layout pass — which is why the long playlist hitched
        // during the bottom overscroll while the short 我喜欢的音乐 list, same
        // view, did not.
        let tracks = displayedTracks
        let addedIDs = addedExternalIDs
        let currentExternalID = player.currentSong?.source == .online
            ? player.currentSong?.externalID
            : nil

        return ScrollView {
            LazyVStack(spacing: 0) {
                header
                ForEach(tracks) { track in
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
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
            }
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
        // 用浮层而不是 safeAreaInset：inset 会削掉底部内容，迷你播放条后面的
        // 画面没了，它的毛玻璃采样不到颜色就渲染成一条黑边。浮层让内容继续
        // 铺到屏幕底部，播放条保持原本的观感。
        .overlay(alignment: .bottom) {
            if selection.isActive {
                selectionBar
                    .transition(.opacity)
            }
        }
    }

    private var selectionBar: some View {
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
                    actions.sheet = .onlinePlaylist(selection.tracks)
                    selection.end()
                }
            ],
            onCancel: { selection.end() }
        )
    }

    private func runBatch(_ body: @escaping () async -> Void) {
        guard !isBatchWorking else { return }
        isBatchWorking = true
        Task { @MainActor in
            await body()
            isBatchWorking = false
        }
    }

    private var header: some View {
        HStack(spacing: Sp.m) {
            RemoteArtwork(url: playlist.coverURL, side: 96, cornerRadius: Rd.card)
            VStack(alignment: .leading, spacing: Sp.xxs) {
                Text(playlist.displayName)
                    .font(Ty.sectionTitle)
                    .lineLimit(2)
                Text("\(displayedTracks.count) 首 · 在线")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Sp.gutter)
        .padding(.vertical, Sp.l)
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
            OnlineTrackMenuItems(
                track: track,
                playlist: playlist,
                actions: actions,
                onRemove: { remove(track) },
                onUnlike: { unlike(track) }
            )
        }
    }

    private func unlike(_ track: OnlineTrack) {
        Task { @MainActor in
            do {
                try await online.setLiked(false, track: track)
                library.applyOnlineLike(false, externalID: track.externalID)
                tracks.removeAll { $0.externalID == track.externalID }
                library.notify("已取消喜欢")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Editing is limited to the account's own playlists: a collected playlist
    /// cannot be written to, so the menu simply does not appear there.
    private func remove(_ track: OnlineTrack) {
        Task { @MainActor in
            do {
                try await online.removeFromPlaylist(playlist, track: track)
                tracks.removeAll { $0.externalID == track.externalID }
                library.notify("已从歌单移除")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func load(force: Bool = false) async {
        if !force, !tracks.isEmpty { return }
        // Reopening a playlist this session already fetched should show its
        // tracks at once rather than a spinner over data that is already in
        // memory.
        if !force, let cached = online.cachedPlaylistTracks(for: playlist.id) {
            tracks = cached
            hasLoaded = true
            isLoading = false
            errorMessage = nil
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            tracks = try await online.playlistTracks(of: playlist)
        } catch {
            tracks = []
            errorMessage = error.localizedDescription
            AppLog.log("Playlist \(playlist.id) failed: \(error.localizedDescription)")
        }
        hasLoaded = true
        isLoading = false
    }

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            await OnlinePlayback.play(
                track,
                from: displayedTracks,
                title: playlist.displayName,
                service: online,
                library: library,
                player: player,
                existing: songs
            )
        }
    }
}
