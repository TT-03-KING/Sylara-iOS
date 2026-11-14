import SwiftData
import SwiftUI

/// The full daily recommendation list, reached from the card on the 在线 home.
///
/// The home screen shows it as one collection rather than an inline strip: the
/// list runs to 30 tracks, and putting them straight on the home screen pushed
/// the playlists below the fold.
struct OnlineDailyView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    /// Backs the long-press menu's sheets.
    @State private var actions = OnlineTrackActions()

    private var tracks: [OnlineTrack] { online.dailyTracks }

    private var addedExternalIDs: Set<String> {
        Set(songs.compactMap { $0.source == .online ? $0.externalID : nil })
    }

    var body: some View {
        Group {
            if tracks.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "今天还没有推荐",
                    message: "下拉刷新试试，或稍后再来看看。"
                )
            } else {
                list
            }
        }
        .pageBackdrop(grouped: false)
        .onlineTrackSheets(actions)
        .navigationTitle("每日推荐")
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
                title: "每日推荐",
                service: online,
                library: library,
                player: player,
                existing: songs
            )
        }
    }
}
