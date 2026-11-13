import SwiftUI

/// The bar that floats above the tab bar.
///
/// The swipe does not move the bar. It moves the song information *inside* it,
/// the way the system music app does: the artwork on the left and the play
/// button on the right are the two edges of that track, and anything sliding
/// past them is clipped away. The bar itself only breathes up a couple of
/// points while the drag is live, and switches to the neighbouring song —
/// artwork included — once the swipe commits.
///
/// This replaced a design that slid three whole glass cards sideways. Every one
/// of them carried its own material, shadow and artwork, and all of it was
/// animated at once, which is what made the swipe feel heavy. Here exactly one
/// material exists and it never animates: only text moves.
struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    /// Supplied by `RootView` from the real tab bar, so the two bars line up.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

    /// Horizontal travel of the information track. Positive drags to the right.
    @State private var dragX: CGFloat = 0
    @State private var dragAxis: DragAxis?

    /// The cover is inset equally top and bottom, which is what gives the bar
    /// its equal margins instead of a slab of padding above the text.
    private var artworkSide: CGFloat { max(26, barHeight - 16) }
    private var artworkRadius: CGFloat { artworkSide * 0.24 }
    private var barCornerRadius: CGFloat { barHeight / 2 }

    private let leadingPadding: CGFloat = 14
    private let trailingPadding: CGFloat = 10
    private let rowSpacing: CGFloat = 10
    /// Gap between one song's information and the next one's.
    private let stripGap: CGFloat = 28
    private let buttonSide: CGFloat = 30

    /// Explicit because the private stored properties below would otherwise
    /// make the synthesised memberwise initialiser private too.
    init(barHeight: CGFloat = LayoutMetrics.miniPlayerHeight, openPlayer: @escaping () -> Void) {
        self.barHeight = barHeight
        self.openPlayer = openPlayer
    }

    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous)
    }

    var body: some View {
        if let song = player.currentSong {
            GeometryReader { geometry in
                let stripWidth = max(
                    40,
                    geometry.size.width - leadingPadding - trailingPadding
                        - artworkSide - buttonSide - rowSpacing * 2
                )
                let pitch = stripWidth + stripGap
                let progress = min(1, abs(dragX) / max(1, pitch))

                HStack(spacing: rowSpacing) {
                    artwork(for: song)
                    track(for: song, width: stripWidth)
                    playButton
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .frame(width: geometry.size.width, height: barHeight)
                .clipShape(panelShape)
                .glassPanel(cornerRadius: barCornerRadius)
                // Subtle: a wide shadow visually widens the capsule past the
                // tab bar's edges, which is exactly what it must not do.
                .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                // A few points of lift while the drag is live, so the bar reads
                // as the thing being handled.
                .scaleEffect(1 + 0.03 * progress)
                .contentShape(panelShape)
                .gesture(dragGesture(pitch: pitch, stripWidth: stripWidth))
                .onTapGesture { openPlayer() }
            }
            .frame(height: barHeight)
            .onDisappear { resetDragState() }
        }
    }

    // MARK: - Pieces

    private func artwork(for song: Song) -> some View {
        ArtworkView(song: song, cornerRadius: artworkRadius, maxSide: 200)
            .frame(width: artworkSide, height: artworkSide)
            .clipShape(RoundedRectangle(cornerRadius: artworkRadius, style: .continuous))
            // Fixed on purpose: it is the left edge of the track, so it holds
            // still while the information slides past it, and changes only when
            // the song does.
            .accessibilityHidden(true)
    }

    /// The clipped window between the artwork and the play button. Only what is
    /// inside it is drawn; the neighbouring songs are parked one full width
    /// outside and slide in with the drag.
    private func track(for song: Song, width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            if let previous = player.previousQueueSong {
                info(previous, width: width, isCurrent: false)
                    .offset(x: dragX - (width + stripGap))
            }

            if let next = player.nextQueueSong {
                info(next, width: width, isCurrent: false)
                    .offset(x: dragX + (width + stripGap))
            }

            info(song, width: width, isCurrent: true)
                .offset(x: dragX)
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
    }

    private func info(_ song: Song, width: CGFloat, isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(leadingLine(for: song, isCurrent: isCurrent))
                .font(Ty.caption.weight(.medium))
                .foregroundStyle(.primary.opacity(0.86))
                .lineLimit(1)
            Text("\(song.title) · \(song.displayArtist)")
                .font(Ty.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        // The neighbouring songs are parked off the track, but they are still
        // built: without this VoiceOver would read a song that is not playing.
        .accessibilityHidden(!isCurrent)
    }

    private var playButton: some View {
        Button {
            player.togglePlayPause()
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 16, weight: .bold))
                .frame(width: buttonSide, height: buttonSide)
        }
        .buttonStyle(.plain)
        .minimumHitTarget()
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
    }

    // MARK: - Gesture

    /// One curve for every settle. Critically damped, so a bar that has arrived
    /// stops there instead of springing back.
    private static let settle = Animation.spring(response: 0.26, dampingFraction: 1)

    /// Share of the track a drag has to cover to commit, and how far it may be
    /// pulled before that. The two used to disagree, which made a card that had
    /// already looked settled snap back.
    private static let snapRatio: CGFloat = 0.22
    private static let dragLimitRatio: CGFloat = 0.55
    private static let predictedRatio: CGFloat = 0.40

    /// Direction of the current drag, decided once on the first move so a
    /// vertical scribble hands the gesture back to the page instead of locking
    /// the track.
    private enum DragAxis {
        case horizontal
        case vertical
    }

    private func dragGesture(pitch: CGFloat, stripWidth: CGFloat) -> some Gesture {
        let threshold = stripWidth * Self.snapRatio
        let limit = stripWidth * Self.dragLimitRatio
        let predictedLimit = stripWidth * Self.predictedRatio

        return DragGesture(minimumDistance: 6)
            .onChanged { value in
                if dragAxis == nil {
                    // A cancelled gesture never settles, so a fresh one must not
                    // start from whatever offset was left behind.
                    if dragX != 0, value.translation == .zero {
                        dragX = 0
                    }
                    dragAxis = abs(value.translation.width) > abs(value.translation.height)
                        ? .horizontal
                        : .vertical
                }
                guard dragAxis == .horizontal else { return }
                dragX = clamped(value.translation.width, limit: limit)
            }
            .onEnded { value in
                defer { dragAxis = nil }
                guard dragAxis == .horizontal else { return }
                let horizontal = value.translation.width
                let predicted = value.predictedEndTranslation.width
                if horizontal < -threshold || predicted < -predictedLimit {
                    turn(forward: true, pitch: pitch)
                } else if horizontal > threshold || predicted > predictedLimit {
                    turn(forward: false, pitch: pitch)
                } else {
                    withAnimation(Self.settle) {
                        dragX = 0
                    }
                }
            }
    }

    private func resetDragState() {
        dragAxis = nil
        dragX = 0
    }

    /// Handles the commit without ever moving the track twice.
    ///
    /// The song switches first, inside the same transaction that shifts the
    /// track by exactly one page. The incoming song's information therefore
    /// starts at the very spot it is already drawn at, and one spring carries
    /// it to centre. There is no follow-up commit at the end of the animation,
    /// which is what used to show up as the bar rebounding after it arrived.
    private func turn(forward: Bool, pitch: CGFloat) {
        let hasNeighbour = forward
            ? player.nextQueueSong != nil
            : player.previousQueueSong != nil
        guard hasNeighbour else {
            withAnimation(Self.settle) {
                dragX = 0
            }
            return
        }

        let start = dragX
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if forward {
                player.next()
            } else {
                player.previous(restartCurrent: false)
            }
            dragX = forward ? start + pitch : start - pitch
        }

        // SwiftUI keeps one value per run loop turn, so the compensation has to
        // reach the screen before the spring starts: setting both in the same
        // turn would animate from the pre-swap position and drag the new
        // information in from the wrong side. The compensating frame is
        // indistinguishable from the frame before it, so nothing flickers.
        DispatchQueue.main.async {
            withAnimation(Self.settle) {
                dragX = 0
            }
        }
    }

    private func clamped(_ translation: CGFloat, limit: CGFloat) -> CGFloat {
        var value = min(limit, max(-limit, translation))
        if player.nextQueueSong == nil {
            value = max(0, value)
        }
        if player.previousQueueSong == nil {
            value = min(0, value)
        }
        return value
    }

    // MARK: - Content

    /// Shows the current lyric line for the playing song, and stays neutral
    /// while lyrics are still loading instead of claiming that the song has
    /// none. The neighbours show their album, since their lyrics are not what
    /// is playing yet.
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
