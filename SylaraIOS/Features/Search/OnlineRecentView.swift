import SwiftData
import SwiftUI

/// The account's recent plays, reached from the last card of 我的歌单.
///
/// Folded into a card rather than kept as its own shelf: it is a history, not a
/// collection, and giving it a full-width row put it ahead of the playlists the
/// user actually curates.
struct OnlineRecentView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    /// Backs the long-press menu's sheets.
    @State private var actions = OnlineTrackActions()

    private var tracks: [OnlineTrack] { online.recentTracks }

    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    var body: some View {
        Group {
            if tracks.isEmpty {
                EmptyStateView(
                    icon: "clock.arrow.circlepath",
                    title: "还没有最近播放",
                    message: "播放几首歌之后，这里会显示最近听过的内容。"
                )
            } else {
                list
            }
        }
        .pageBackdrop(grouped: false)
        .onlineTrackSheets(actions)
        .navigationTitle("最近播放")
        .navigationBarTitleDisplayMode(.inline)
        // No trailing menu on purpose: "全部加入资料库" resolved every track
        // silently and the songs never show up in the 音乐 tab (online rows
        // are filtered out there), so it read as a button that does nothing.
        // Per-song actions live in the row's long-press menu.
    }

    private var list: some View {
        // Resolved once for the whole list: rebuilding the "already in library"
        // set per row costs one full pass over the library each time, which is
        // invisible on a short list and a hitch on a long one.
        let addedIDs = addedExternalIDs
        let currentExternalID = player.currentSong?.source == .online
            ? player.currentSong?.externalID
            : nil

        return ScrollView {
            LazyVStack(spacing: 0) {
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
            .padding(.top, Sp.s)
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
        .refreshable { await online.loadHome(force: true) }
    }

    private func play(_ track: OnlineTrack) {
        Task { @MainActor in
            await OnlinePlayback.play(
                track,
                from: tracks,
                title: "最近播放",
                service: online,
                library: library,
                player: player,
                existing: songs
            )
        }
    }
}
