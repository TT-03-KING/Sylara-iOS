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
    @State private var selection = OnlineTrackSelection()
    @State private var isBatchWorking = false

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
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if selection.isActive {
                    Button("全选") {
                        selection.setAll(tracks, selected: selection.count != tracks.count)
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
                    OnlineSelectableRow(
                        active: selection.isActive,
                        selected: selection.contains(track)
                    ) {
                        OnlineTrackRow(
                            track: track,
                            isAdded: addedIDs.contains(track.externalID),
                            isCurrent: currentExternalID == track.externalID
                        )
                        .contentShape(Rectangle())
                    }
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
                    Divider()
                        .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                }
            }
            .padding(.top, Sp.s)
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
        .refreshable { await online.loadHome(force: true) }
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
