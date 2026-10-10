import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    var body: some View {
        if let song = player.currentSong {
            HStack(spacing: 9) {
                Button(action: openPlayer) {
                    HStack(spacing: 9) {
                        ArtworkView(song: song, cornerRadius: 10)
                            .frame(width: 42, height: 42)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(currentLyricText ?? "暂无歌词")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.86))
                                .lineLimit(1)
                            Text("\(song.title) · \(song.displayArtist)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 6)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)

            }
            .padding(7)
            .glassPanel(cornerRadius: 15)
            .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onEnded { value in
                        let horizontal = value.translation.width
                        guard abs(horizontal) > abs(value.translation.height),
                              abs(horizontal) > 48 else {
                            return
                        }
                        if horizontal < 0 {
                            player.previous()
                        } else {
                            player.next()
                        }
                    }
            )
        }
    }

    private var currentLyricText: String? {
        guard let index = player.currentLyricIndex,
              player.lyricsDocument.lines.indices.contains(index) else {
            return nil
        }
        let line = player.lyricsDocument.lines[index].text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }
}
