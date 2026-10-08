import SwiftUI

struct PlaybackQueueView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        NavigationStack {
            List {
                if player.queue.isEmpty {
                    Text("播放队列为空")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(player.queue.enumerated()), id: \.element.id) { index, song in
                        Button {
                            player.playQueueIndex(index)
                        } label: {
                            HStack(spacing: 12) {
                                ArtworkView(song: song, cornerRadius: 9)
                                    .frame(width: 46, height: 46)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(song.title)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(
                                            player.currentSong?.id == song.id
                                                ? Color.accentColor
                                                : Color.primary
                                        )
                                        .lineLimit(1)
                                    Text(song.displayArtist)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                if player.currentSong?.id == song.id {
                                    Image(systemName: player.isPlaying ? "waveform" : "pause")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(player.queueTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(PlaybackMode.allCases) { mode in
                            Button {
                                player.playbackMode = mode
                            } label: {
                                if player.playbackMode == mode {
                                    Label(mode.title, systemImage: "checkmark")
                                } else {
                                    Text(mode.title)
                                }
                            }
                        }
                    } label: {
                        Label(player.playbackMode.title, systemImage: player.playbackMode.icon)
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
