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
    }
}

struct PlaybackQueueContent: View {
    @Environment(AudioPlayerService.self) private var player
    var showsNowPlayingHeader = true

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if showsNowPlayingHeader {
                    nowPlayingHeader
                }
                modeControls
                queueSection
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var nowPlayingHeader: some View {
        if let song = player.currentSong {
            HStack(spacing: 14) {
                ArtworkView(song: song, cornerRadius: 14)
                    .frame(width: 68, height: 68)
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

                VStack(alignment: .leading, spacing: 4) {
                    Text(song.title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(song.displayArtist)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text("当前没有正在播放的歌曲")
                .font(.system(size: 15, weight: .medium))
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
            VStack(spacing: 6) {
                Image(systemName: mode.icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(mode.shortTitle)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.72))
            .background(
                isSelected
                    ? Color.white.opacity(0.16)
                    : Color.white.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 15, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title)
    }

    private var repeatButton: some View {
        let isSelected = player.repeatMode != .off
        return Button {
            player.cycleRepeatMode()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: player.repeatMode.icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(player.repeatMode.shortTitle)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.72))
            .background(
                isSelected
                    ? Color.white.opacity(0.16)
                    : Color.white.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 15, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.repeatMode.title)
    }

    @ViewBuilder
    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("接下来")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)

            if player.queue.isEmpty {
                Text("播放队列为空")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(Array(player.queue.enumerated()), id: \.element.id) { index, song in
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
            HStack(spacing: 12) {
                ArtworkView(song: song, cornerRadius: 9)
                    .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 3) {
                    Text(song.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isCurrent ? Color.white : Color.white.opacity(0.82))
                        .lineLimit(1)
                    Text(song.displayArtist)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }

                Spacer()

                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 7)
            .background(
                isCurrent ? Color.white.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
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
