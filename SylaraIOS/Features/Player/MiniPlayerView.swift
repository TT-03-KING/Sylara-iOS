import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    var body: some View {
        if let song = player.currentSong {
            HStack(spacing: 11) {
                Button(action: openPlayer) {
                    HStack(spacing: 11) {
                        ArtworkView(song: song, cornerRadius: 10)
                            .frame(width: 50, height: 50)

                        VStack(alignment: .leading, spacing: 1) {
                            if let lyric = currentLyricText {
                                Text(lyric)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.82))
                                    .lineLimit(1)
                            }
                            Text(song.title)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            Text(song.displayArtist)
                                .font(.system(size: 10))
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
                        .font(.system(size: 18, weight: .bold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
            }
            .padding(8)
            .glassPanel(cornerRadius: 17)
            .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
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
