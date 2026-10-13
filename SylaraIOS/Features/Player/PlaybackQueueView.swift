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

    /// Text colour for this panel. It follows the user's player colour setting so
    /// changing it also applies here, instead of the panel hard-coding white.
    private var textColor: Color { settings.playerTextColor }

    var body: some View {
        ScrollView {
            VStack(spacing: Sp.l + 2) {
                if showsNowPlayingHeader {
                    nowPlayingHeader
                }
                modeControls
                queueSection
            }
            .padding(.horizontal, Sp.playerGutter)
            // Matches the player's own top inset: the panel is presented as an
            // overlay under the compact header, so without this the first rows
            // sit behind it.
            .padding(.top, NowPlayingView.compactHeaderHeight + Sp.m)
            .padding(.bottom, Sp.xxxl)
        }
        .scrollIndicators(.hidden)
    }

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

    private var modeControls: some View {
        HStack(spacing: 9) {
            ForEach(PlaybackMode.allCases) { mode in
                modeButton(mode)
            }
            repeatButton
        }
    }

    private func modeButton(_ mode: PlaybackMode) -> some View {
        let isSelected = player.playbackMode == mode
        return Button {
            player.playbackMode = mode
        } label: {
            VStack(spacing: Sp.xs) {
                Image(systemName: mode.icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(mode.shortTitle)
                    .font(Ty.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
            .foregroundStyle(isSelected ? textColor : textColor.opacity(0.72))
            .background(
                isSelected
                    ? textColor.opacity(0.16)
                    : textColor.opacity(0.06),
                in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title)
        .animation(Motion.panel, value: isSelected)
    }

    private var repeatButton: some View {
        let isSelected = player.repeatMode != .off
        return Button {
            player.cycleRepeatMode()
        } label: {
            VStack(spacing: Sp.xs) {
                Image(systemName: player.repeatMode.icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(player.repeatMode.shortTitle)
                    .font(Ty.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
            .foregroundStyle(isSelected ? textColor : textColor.opacity(0.72))
            .background(
                isSelected
                    ? textColor.opacity(0.16)
                    : textColor.opacity(0.06),
                in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.repeatMode.title)
        .animation(Motion.panel, value: isSelected)
    }

    @ViewBuilder
    private var queueSection: some View {
        VStack(alignment: .leading, spacing: Sp.s + 2) {
            Text("接下来")
                .font(.headline)
                .foregroundStyle(textColor)
                .frame(maxWidth: .infinity, alignment: .leading)

            if player.queue.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "播放队列为空",
                    message: "从资料库选一首歌开始播放。",
                    compact: true
                )
            } else {
                LazyVStack(spacing: Sp.xs + 2) {
                    // Enumerating the queue built a fresh array of tuples on
                    // every redraw, which destabilised row identity.
                    ForEach(player.queue) { song in
                        let index = player.queue.firstIndex { $0.id == song.id } ?? 0
                        queueRow(song, index: index)
                    }
                }
            }
        }
    }

    private func queueRow(_ song: Song, index: Int) -> some View {
        let isCurrent = player.currentSong?.id == song.id
        return Button {
            player.playQueueIndex(index)
        } label: {
            HStack(spacing: LayoutMetrics.songRowSpacing) {
                ArtworkView(song: song, cornerRadius: 9)
                    .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(Ty.rowTitle)
                        .foregroundStyle(isCurrent ? textColor : textColor.opacity(0.82))
                        .lineLimit(1)
                    Text(song.displayArtist)
                        .font(Ty.rowSubtitle)
                        .foregroundStyle(textColor.opacity(0.62))
                        .lineLimit(1)
                }

                Spacer()

                if isCurrent {
                    NowPlayingBarsView(isPlaying: player.isPlaying)
                        .frame(width: 26, height: 18)
                }
            }
            .padding(.vertical, Sp.xs)
            .padding(.horizontal, Sp.xs + 3)
            .background(
                isCurrent ? textColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension PlaybackMode {
    var shortTitle: String {
        switch self {
        case .sequential: return "顺序"
        case .trueRandom: return "随机"
        case .stableRandom: return "固定"
        }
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
