import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void
    @GestureState private var swipeOffset: CGFloat = 0

    var body: some View {
        if let song = player.currentSong {
            GeometryReader { geometry in
                let threshold = geometry.size.width * 0.30
                ZStack {
                    if swipeOffset < 0, let next = player.nextQueueSong {
                        HStack {
                            Spacer()
                            previewArtwork(next)
                        }
                        .padding(.trailing, 10)
                        .opacity(min(1, abs(swipeOffset) / max(threshold, 1)))
                    }

                    if swipeOffset > 0, let previous = player.previousQueueSong {
                        HStack {
                            previewArtwork(previous)
                            Spacer()
                        }
                        .padding(.leading, 10)
                        .opacity(min(1, abs(swipeOffset) / max(threshold, 1)))
                    }

                    playerCard(song: song)
                        .offset(x: swipeOffset)
                        .gesture(
                            DragGesture(minimumDistance: 10)
                                .updating($swipeOffset) { value, state, _ in
                                    guard abs(value.translation.width)
                                            > abs(value.translation.height) else {
                                        return
                                    }
                                    state = min(140, max(-140, value.translation.width))
                                }
                                .onEnded { value in
                                    let horizontal = value.translation.width
                                    if horizontal < -threshold {
                                        player.next()
                                    } else if horizontal > threshold {
                                        player.previous(restartCurrent: false)
                                    }
                                }
                        )
                }
                .frame(width: geometry.size.width, height: 58)
            }
            .frame(height: 58)
        }
    }

    private func playerCard(song: Song) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 9) {
                ArtworkView(song: song, cornerRadius: 10, maxSide: 200)
                    .frame(width: 42, height: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text(leadingLine(for: song))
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
            .onTapGesture(perform: openPlayer)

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
    }

    private func previewArtwork(_ song: Song) -> some View {
        ArtworkView(song: song, cornerRadius: 10, maxSide: 200)
            .frame(width: 42, height: 42)
    }

    /// Shows the current lyric line, and stays neutral while lyrics are still
    /// loading instead of briefly claiming that the song has none.
    private func leadingLine(for song: Song) -> String {
        currentLyricText ?? song.displayAlbum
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
