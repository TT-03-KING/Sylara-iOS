import SwiftUI

struct PlaybackQueueView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PlaybackQueueContent()
                .background(.ultraThinMaterial)
                .navigationTitle("播放队列")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        // This panel is presented over the player, which is always dark. Without
        // this, a standalone push of the queue rendered white text on a light
        // background.
        .preferredColorScheme(.dark)
    }
}

struct PlaybackQueueContent: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(AppSettings.self) private var settings
    var showsNowPlayingHeader = true

    /// Reordering is a mode, not a gesture inside the scrolling list.
    ///
    /// A custom `onDrag`/`onDrop` reorder was tried twice and never behaved:
    /// the system snapshot scaled the row up ("吸出来"), and the live reorder
    /// based on hover events did not open a gap reliably. A plain `List` made
    /// of the queue in edit mode uses UIKit's own reorder — rows keep their
    /// size, the neighbours slide, and the drop slot is the real insertion
    /// point. The trade-off is an explicit 排序 button.
    @State private var isReordering = false

    /// Text colour for this panel. It follows the user's player colour setting so
    /// changing it also applies here, instead of the panel hard-coding white.
    private var textColor: Color { settings.playerTextColor }

    var body: some View {
        if isReordering {
            reorderList
        } else {
            browsingContent
        }
    }

    // MARK: - 正常浏览

    private var browsingContent: some View {
        ScrollView {
            VStack(spacing: Sp.l + 2) {
                if showsNowPlayingHeader {
                    nowPlayingHeader
                }
                modeControls
                queueSection
            }
            .padding(.horizontal, Sp.playerGutter)
            // No top inset of its own: inside the player the surrounding panel
            // already clears the floating header, and adding a second one here
            // doubled that gap.
            .padding(.bottom, Sp.xxxl)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - 排序模式

    private var reorderList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("拖动调整播放顺序")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(textColor.opacity(0.75))
                Spacer()
                Button("完成") {
                    isReordering = false
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(textColor)
            }
            .padding(.horizontal, Sp.playerGutter)
            .padding(.vertical, Sp.s)

            List {
                // The whole queue, not just "接下来": offsets in the list then
                // map one-to-one onto `player.queue`, which is what
                // `onMove` hands back.
                ForEach(Array(player.queue.enumerated()), id: \.element.id) { index, song in
                    HStack(spacing: LayoutMetrics.songRowSpacing) {
                        if index == player.currentIndex {
                            Image(systemName: "speaker.wave.2.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(textColor)
                                .frame(width: 16)
                        } else {
                            Text("\(index + 1)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(textColor.opacity(0.5))
                                .frame(width: 16)
                        }
                        ArtworkView(song: song, cornerRadius: 9)
                            .frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(Ty.rowTitle)
                                .foregroundStyle(textColor.opacity(0.85))
                                .lineLimit(1)
                            Text(song.displayArtist)
                                .font(Ty.rowSubtitle)
                                .foregroundStyle(textColor.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .onMove { offsets, destination in
                    player.moveQueueSongs(fromOffsets: offsets, toOffset: destination)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Handles always visible: entering this mode IS the intent to
            // reorder, so an extra "编辑" tap would be noise.
            .environment(\.editMode, .constant(.active))
        }
    }

    // MARK: - 头部

    @ViewBuilder
    private var nowPlayingHeader: some View {
        if let song = player.currentSong {
            HStack(spacing: Sp.l) {
                ArtworkView(song: song, cornerRadius: Rd.card)
                    .frame(width: 68, height: 68)
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

                VStack(alignment: .leading, spacing: Sp.xs) {
                    Text(song.title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(textColor)
                        .lineLimit(2)
                    Text(song.displayArtist)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(textColor.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("当前没有正在播放的歌曲")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The mode picker reads as a choice, not as four peer buttons.
    ///
    /// It used to live both here and in Settings under two different names
    /// ("顺序/随机/固定" versus "顺序播放/真随机/固定随机"), which looked like two
    /// settings. This is the one place that changes it; Settings shows it as the
    /// default and follows along.
    private var modeControls: some View {
        HStack(spacing: Sp.s) {
            Menu {
                Picker("播放模式", selection: binding(for: player.playbackMode)) {
                    ForEach(PlaybackMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.icon).tag(mode)
                    }
                }
            } label: {
                controlLabel(
                    icon: player.playbackMode.icon,
                    title: playbackModeTitle,
                    highlighted: player.playbackMode != .sequential
                )
            }
            .buttonStyle(.plain)

            Button {
                player.cycleRepeatMode()
            } label: {
                controlLabel(
                    icon: player.repeatMode.icon,
                    title: repeatModeTitle,
                    highlighted: player.repeatMode != .off
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.repeatMode.title)
        }
    }

    private var playbackModeTitle: String {
        switch player.playbackMode {
        case .sequential: return "按顺序"
        case .random: return "随机"
        }
    }

    private var repeatModeTitle: String {
        switch player.repeatMode {
        case .off: return "不循环"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }

    private func binding(for mode: PlaybackMode) -> Binding<PlaybackMode> {
        Binding(
            get: { mode },
            set: { player.playbackMode = $0 }
        )
    }

    private func controlLabel(icon: String, title: String, highlighted: Bool) -> some View {
        HStack(spacing: Sp.xs + 2) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .opacity(0.6)
        }
        .padding(.horizontal, Sp.l)
        .frame(maxWidth: .infinity, minHeight: 62)
        .foregroundStyle(highlighted ? textColor : textColor.opacity(0.72))
        .background(
            highlighted ? textColor.opacity(0.16) : textColor.opacity(0.06),
            in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var queueSection: some View {
        // Resolved once per redraw rather than once per access: the list is
        // built on demand, and reading it in several places rebuilt it
        // repeatedly.
        let upcoming = player.upcomingEntries

        VStack(alignment: .leading, spacing: Sp.s + 2) {
            HStack {
                Text("接下来")
                    .font(.headline)
                    .foregroundStyle(textColor)
                Spacer()
                if player.queue.count > 1 {
                    Button {
                        isReordering = true
                    } label: {
                        Label("排序", systemImage: "arrow.up.arrow.down")
                            .font(.footnote.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(textColor.opacity(0.7))
                }
            }

            if player.queue.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "播放队列为空",
                    message: "从资料库选一首歌开始播放。",
                    compact: true
                )
            } else if upcoming.isEmpty {
                // Nothing follows. That is the truth in two different
                // situations, and saying which one it is saves the reader from
                // wondering whether the list failed to load.
                EmptyStateView(
                    icon: player.repeatMode == .one ? "repeat.1" : "checkmark.circle",
                    title: player.repeatMode == .one ? "单曲循环中" : "已是最后一首",
                    message: player.repeatMode == .one
                        ? "这首会一直重复，不会自动切下一首。"
                        : (player.queue.count <= 1
                            ? "队列里只有这一首。"
                            : "队列中后面没有其他歌曲了。"),
                    compact: true
                )
            } else {
                LazyVStack(spacing: Sp.xs + 2) {
                    ForEach(upcoming) { entry in
                        // The index comes from the entry, not from its position:
                        // in list repeat the list wraps, so position and queue
                        // index part ways after the last song.
                        queueRow(entry.song, index: entry.index)
                    }
                }
            }
        }
    }

    /// A row in "接下来".
    ///
    /// It only ever renders songs that are still to come — the current song has
    /// its own header above — so there is no current-row highlight or playing
    /// indicator to draw here.
    private func queueRow(_ song: Song, index: Int) -> some View {
        Button {
            player.playQueueIndex(index)
        } label: {
            HStack(spacing: LayoutMetrics.songRowSpacing) {
                ArtworkView(song: song, cornerRadius: 9)
                    .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(Ty.rowTitle)
                        .foregroundStyle(textColor.opacity(0.82))
                        .lineLimit(1)
                    Text(song.displayArtist)
                        .font(Ty.rowSubtitle)
                        .foregroundStyle(textColor.opacity(0.62))
                        .lineLimit(1)
                }

                Spacer()
            }
            .padding(.vertical, Sp.xs)
            .padding(.horizontal, Sp.xs + 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension RepeatMode {
    var shortTitle: String {
        switch self {
        case .off: return "循环"
        case .all: return "列表"
        case .one: return "单曲"
        }
    }
}
