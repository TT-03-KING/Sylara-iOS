import SwiftUI

/// The bar that floats above the tab bar.
///
/// The swipe does not move the bar. It moves the song information *inside* it,
/// the way the system music app does: the artwork on the left and the controls
/// on the right are the two edges of that track, and anything sliding past them
/// is clipped away. The bar itself only breathes up a couple of points while
/// the drag is live.
///
/// The switch itself is a cross-fade, not a slide: the outgoing title fades out
/// while the incoming one fades in on the same spot, and the artwork fades with
/// them. Sliding a whole page across and then snapping back was both heavy — the
/// earlier version animated three complete glass cards at once — and the source
/// of the little rebound at the end.
struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    /// Supplied by `RootView` from the real tab bar, so the two bars line up.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

    /// Horizontal travel of the information track. Positive drags to the right.
    @State private var dragX: CGFloat = 0
    @State private var dragAxis: DragAxis?

    /// How lifted the bar is, 0...1. Kept separately from `dragX` on purpose:
    /// the commit shifts `dragX` by a whole page to hand the track over to the
    /// next song, and anything derived from it jumped at that instant — the bar
    /// visibly popped bigger for one frame, then eased back. This value only
    /// follows the finger.
    @State private var lift: CGFloat = 0

    private var artworkSide: CGFloat { max(26, barHeight - 14) }
    private var artworkRadius: CGFloat { artworkSide * 0.24 }
    private var barCornerRadius: CGFloat { barHeight / 2 }

    /// A modest inset, not the corner radius: aligning the cover with the end of
    /// the curve left a visible void between the capsule's edge and the artwork.
    /// The reference sits the cover close to the edge with the corner curving
    /// around it.
    private var leadingPadding: CGFloat { 16 }
    private let trailingPadding: CGFloat = 16
    private let rowSpacing: CGFloat = 10
    /// Gap between one song's information and the next one's.
    private let stripGap: CGFloat = 24
    private let buttonSide: CGFloat = 28
    private let buttonSpacing: CGFloat = 12

    private var controlsWidth: CGFloat { buttonSide * 2 + buttonSpacing }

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
                        - artworkSide - controlsWidth - rowSpacing * 2
                )
                let pitch = stripWidth + stripGap

                ZStack(alignment: .trailing) {
                    // The drag lives on a layer that is never scaled and never
                    // re-shaped: scaling the view that owns a gesture changes
                    // its coordinate space mid-gesture, and the drag used to be
                    // cancelled half way — the strip froze with the finger still
                    // moving, then a new gesture pulled it back to zero.
                    Color.clear
                        .contentShape(panelShape)
                        .highPriorityGesture(dragGesture(pitch: pitch, stripWidth: stripWidth))
                        .onTapGesture { openPlayer() }

                    // Everything drawn is inert, so the touch always reaches the
                    // layer above; the buttons get their own live copy on top.
                    HStack(spacing: rowSpacing) {
                        cover(for: song)
                        track(for: song, width: stripWidth, pitch: pitch)
                        Color.clear.frame(width: controlsWidth, height: 1)
                    }
                    .padding(.leading, leadingPadding)
                    .padding(.trailing, trailingPadding)
                    .frame(width: geometry.size.width, height: barHeight)
                    .clipShape(panelShape)
                    .glassPanel(cornerRadius: barCornerRadius)
                    // Subtle: a wide shadow visually widens the capsule past
                    // the tab bar's edges, which is exactly what it must not do.
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                    .scaleEffect(1 + 0.03 * lift)
                    .allowsHitTesting(false)

                    controls(pitch: pitch)
                        .padding(.trailing, trailingPadding)
                        .scaleEffect(1 + 0.03 * lift)
                }
                .frame(width: geometry.size.width, height: barHeight)
            }
            .frame(height: barHeight)
            .onDisappear { resetDragState() }
        }
    }

    // MARK: - Pieces

    /// Fixed on purpose: the cover is the left edge of the track, so it holds
    /// still while the information slides, and cross-fades when the song does.
    private func cover(for song: Song) -> some View {
        ZStack {
            ArtworkView(song: song, cornerRadius: artworkRadius, maxSide: 200)
                .id(song.id)
                .transition(.opacity)
                .clipShape(RoundedRectangle(cornerRadius: artworkRadius, style: .continuous))
        }
        .frame(width: artworkSide, height: artworkSide)
        .accessibilityHidden(true)
    }

    /// The clipped window between the cover and the controls. Only what is
    /// inside it is drawn; the neighbouring songs are parked one full width
    /// outside and slide in with the drag, fading slightly as they travel.
    ///
    /// The fade is derived from where a line sits, never from which role it
    /// plays, so the instant the songs swap at the same x nothing changes
    /// appearance — that is what keeps the hand-off invisible.
    private func track(for song: Song, width: CGFloat, pitch: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            if let previous = player.previousQueueSong {
                line(previous, width: width, isCurrent: false)
                    .offset(x: dragX - (width + stripGap))
                    .opacity(fade(at: dragX - (width + stripGap), pitch: pitch))
            }

            if let next = player.nextQueueSong {
                line(next, width: width, isCurrent: false)
                    .offset(x: dragX + (width + stripGap))
                    .opacity(fade(at: dragX + (width + stripGap), pitch: pitch))
            }

            line(song, width: width, isCurrent: true)
                .offset(x: dragX)
                .opacity(fade(at: dragX, pitch: pitch))
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
    }

    private func fade(at x: CGFloat, pitch: CGFloat) -> Double {
        let progress: Double = Double(min(1, abs(x) / max(1, pitch)))
        return 1 - 0.45 * progress
    }

    private func line(_ song: Song, width: CGFloat, isCurrent: Bool) -> some View {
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

    private func controls(pitch: CGFloat) -> some View {
        HStack(spacing: buttonSpacing) {
            controlButton(
                icon: player.isPlaying ? "pause.fill" : "play.fill",
                label: player.isPlaying ? "暂停" : "播放"
            ) {
                player.togglePlayPause()
            }

            controlButton(icon: "forward.fill", label: "下一首") {
                // Same path as a swipe, so both ways of skipping feel like one
                // gesture: the next line slides in from the right, the cover
                // cross-fades with it.
                commit(forward: true, pitch: pitch)
            }
        }
        .frame(width: controlsWidth)
    }

    private func controlButton(
        icon: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .bold))
                // Full bar height, so the target is comfortable without a
                // `minimumHitTarget` frame that would widen the row.
                .frame(width: buttonSide, height: max(30, barHeight - 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Gesture

    /// The artwork's cross-fade. It is the only thing that changes at the moment
    /// of the switch, and it changes without moving.
    private static let crossfade = Animation.easeInOut(duration: 0.24)

    /// The track's follow-through after release. Eased out, so it decelerates
    /// into place instead of stopping dead or bouncing.
    private static let settle = Animation.easeOut(duration: 0.28)

    /// Share of the track a drag has to cover to commit, and how far it may be
    /// pulled. The drag is allowed to travel the whole track — the swipe follows
    /// the finger all the way, as in the reference — while the switch itself is
    /// still a cross-fade.
    private static let snapRatio: CGFloat = 0.25
    private static let dragLimitRatio: CGFloat = 1.0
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
                lift = min(1, abs(dragX) / max(1, limit))
            }
            .onEnded { value in
                defer { dragAxis = nil }
                guard dragAxis == .horizontal else { return }
                let horizontal = value.translation.width
                let predicted = value.predictedEndTranslation.width
                if horizontal < -threshold || predicted < -predictedLimit {
                    commit(forward: true, pitch: pitch)
                } else if horizontal > threshold || predicted > predictedLimit {
                    commit(forward: false, pitch: pitch)
                } else {
                    withAnimation(Self.settle) {
                        dragX = 0
                        lift = 0
                    }
                }
            }
    }

    private func resetDragState() {
        dragAxis = nil
        dragX = 0
        lift = 0
    }

    /// Handles the commit without ever moving the track twice.
    ///
    /// The song switches first, inside the same transaction that shifts the
    /// track by exactly one page. The incoming song's line therefore starts at
    /// the very spot it is already drawn at — the compensated frame is
    /// indistinguishable from the frame before it — and one short curve carries
    /// everything to rest. The cover, which does not slide, cross-fades instead.
    private func commit(forward: Bool, pitch: CGFloat) {
        let hasNeighbour = forward
            ? player.nextQueueSong != nil
            : player.previousQueueSong != nil
        guard hasNeighbour else {
            withAnimation(Self.settle) {
                dragX = 0
                lift = 0
            }
            return
        }

        let start = dragX
        // The switch itself is animated so the artwork can cross-fade…
        withAnimation(Self.crossfade) {
            if forward {
                player.next()
            } else {
                player.previous(restartCurrent: false)
            }
        }
        // …while the compensation lands in the same run loop pass, unanimated,
        // so the track never flies to the wrong side.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragX = forward ? start + pitch : start - pitch
        }

        // One pass later the compensation is on screen, and the settle starts
        // from there. Setting both in the same turn would animate from the
        // pre-swap offset instead.
        DispatchQueue.main.async {
            withAnimation(Self.settle) {
                dragX = 0
                lift = 0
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
