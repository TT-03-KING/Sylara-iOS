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
    @State private var isPreparing = false
    /// A failed write, kept apart from `errorMessage` so a failed removal does
    /// not replace the whole list with an error screen.
    @State private var actionError: String?

    /// Set once this screen has its own copy. Until then the session cache is
    /// used, so a playlist opened a second time is drawn on the first frame
    /// instead of showing a spinner for a beat.
    @State private var hasLoaded = false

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
        .navigationTitle(playlist.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !displayedTracks.isEmpty {
                    Menu {
                        Button {
                            prepareAll(thenPlay: true)
                        } label: {
                            Label("播放全部", systemImage: "play.circle")
                        }
                        Button {
                            prepareAll(thenPlay: false)
                        } label: {
                            Label("全部加入资料库", systemImage: "plus.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.primary)
                    }
                    .disabled(isPreparing)
                    .accessibilityLabel("歌单操作")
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
        ScrollView {
            LazyVStack(spacing: 0) {
                header
                ForEach(displayedTracks) { track in
                    row(track)
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
            }
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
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
            if online.session.isLoggedIn, !playlist.isLikedSongs {
                Button {
                    Task { @MainActor in
                        await OnlinePlayback.setLiked(
                            true,
                            track: track,
                            service: online,
                            library: library
                        )
                    }
                } label: {
                    Label("收藏到「我喜欢的音乐」", systemImage: "heart")
                }
            }
            if playlist.supportsTrackEditing {
                Button(role: .destructive) {
                    remove(track)
                } label: {
                    Label("从歌单移除", systemImage: "minus.circle")
                }
            }
            if playlist.isLikedSongs {
                // The liked list has no ordinary track route, so removing from it
                // is an un-like, not a playlist edit.
                Button(role: .destructive) {
                    unlike(track)
                } label: {
                    Label("取消喜欢", systemImage: "heart.slash")
                }
            }
        }
    }

    private func unlike(_ track: OnlineTrack) {
        Task { @MainActor in
            do {
                try await online.setLiked(false, track: track)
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

    private func prepareAll(thenPlay: Bool) {
        guard !isPreparing else { return }
        isPreparing = true
        let snapshot = displayedTracks
        Task { @MainActor in
            defer { isPreparing = false }
            let resolved = await OnlinePlayback.resolve(
                snapshot,
                service: online,
                library: library,
                existing: songs,
                announce: !thenPlay
            )
            guard thenPlay, !resolved.isEmpty else { return }
            player.playAll(in: resolved, title: playlist.displayName)
        }
    }
}
