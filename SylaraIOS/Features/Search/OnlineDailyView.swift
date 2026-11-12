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

    @State private var isPreparing = false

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
        .navigationTitle("每日推荐")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !tracks.isEmpty {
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
                    .accessibilityLabel("推荐操作")
                }
            }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(tracks) { track in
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

    private func prepareAll(thenPlay: Bool) {
        guard !isPreparing else { return }
        isPreparing = true
        let snapshot = tracks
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
            player.playAll(in: resolved, title: "每日推荐")
        }
    }
}
