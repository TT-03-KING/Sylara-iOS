import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    @State private var dragOffset: CGFloat = 0

    private let barHeight: CGFloat = 58
    /// Distance between two bars in the strip. It is wider than the bar so the
    /// neighbouring bars sit fully off screen instead of showing a sliver next
    /// to the rounded corners.
    private let pagePitchOverhang: CGFloat = 44

    var body: some View {
        if let song = player.currentSong {
            GeometryReader { geometry in
                let width = geometry.size.width
                let pitch = width + pagePitchOverhang
                let next = player.nextQueueSong
                let previous = player.previousQueueSong
                let offset = min(pitch, max(-pitch, dragOffset))

                ZStack {
                    if let previous {
                        card(for: previous, isCurrent: false)
                            .offset(x: -pitch + offset)
                    }

                    if let next {
                        card(for: next, isCurrent: false)
                            .offset(x: pitch + offset)
                    }

                    card(for: song, isCurrent: true)
                        .offset(x: offset)
                        .gesture(dragGesture(width: width))
                }
                .frame(width: width, height: barHeight)
            }
            .frame(height: barHeight)
        }
    }

    // MARK: - Cards

    private func card(for song: Song, isCurrent: Bool) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 9) {
                ArtworkView(song: song, cornerRadius: 10, maxSide: 200)
                    .frame(width: 42, height: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text(leadingLine(for: song, isCurrent: isCurrent))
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
            .onTapGesture {
                guard isCurrent else { return }
                openPlayer()
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: isCurrent && player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
        }
        .padding(7)
        .glassPanel(cornerRadius: 15)
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .contentShape(Rectangle())
        .allowsHitTesting(isCurrent)
    }

    // MARK: - Gesture

    private func dragGesture(width: CGFloat) -> some Gesture {
        let threshold = width * 0.26
        return DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else {
                    return
                }
                dragOffset = clamped(
                    value.translation.width,
                    width: width,
                    hasNext: player.nextQueueSong != nil,
                    hasPrevious: player.previousQueueSong != nil
                )
            }
            .onEnded { value in
                let horizontal = value.translation.width
                let predicted = value.predictedEndTranslation.width
                if horizontal < -threshold || predicted < -width * 0.5 {
                    turnPage(width: width, forward: true)
                } else if horizontal > threshold || predicted > width * 0.5 {
                    turnPage(width: width, forward: false)
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                        dragOffset = 0
                    }
                }
            }
    }

    /// Finishes the page turn: the neighbouring bar slides into place, and only
    /// then does the player switch songs, so the strip never jumps.
    private func turnPage(width: CGFloat, forward: Bool) {
        let pitch = width + pagePitchOverhang
        let hasNeighbour = forward
            ? player.nextQueueSong != nil
            : player.previousQueueSong != nil
        guard hasNeighbour else {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                dragOffset = 0
            }
            return
        }

        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
            dragOffset = forward ? -pitch : pitch
        } completion: {
            if forward {
                player.next()
            } else {
                player.previous(restartCurrent: false)
            }
            dragOffset = 0
        }
    }

    private func clamped(
        _ translation: CGFloat,
        width: CGFloat,
        hasNext: Bool,
        hasPrevious: Bool
    ) -> CGFloat {
        let limit = width * 0.62
        var value = min(limit, max(-limit, translation))
        if !hasNext {
            value = max(0, value)
        }
        if !hasPrevious {
            value = min(0, value)
        }
        return value
    }

    // MARK: - Content

    /// Shows the current lyric line for the playing song, and stays neutral
    /// while lyrics are still loading instead of claiming that the song has
    /// none. Previews show the album so the strip reads like a browse control.
    private func leadingLine(for song: Song, isCurrent: Bool) -> String {
        guard isCurrent else { return song.displayAlbum }
        return currentLyricText ?? song.displayAlbum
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
