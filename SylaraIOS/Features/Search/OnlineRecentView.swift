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

    @State private var isPreparing = false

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
        .navigationTitle("最近播放")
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
                    .accessibilityLabel("最近播放操作")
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
                title: "最近播放",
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
            player.playAll(in: resolved, title: "最近播放")
        }
    }
}
