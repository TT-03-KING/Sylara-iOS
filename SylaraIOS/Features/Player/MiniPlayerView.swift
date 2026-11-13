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

    private var artworkSide: CGFloat { max(26, barHeight - 16) }
    private var artworkRadius: CGFloat { artworkSide * 0.24 }
    private var barCornerRadius: CGFloat { barHeight / 2 }

    /// The artwork starts where the capsule's left end stops curving, so its
    /// edge agrees with the shape instead of sitting inside the curve.
    private var leadingPadding: CGFloat { barCornerRadius }
    private let trailingPadding: CGFloat = 10
    private let rowSpacing: CGFloat = 10
    /// Gap between one song's information and the next one's.
    private let stripGap: CGFloat = 24
    private let buttonSide: CGFloat = 28
    private let buttonSpacing: CGFloat = 2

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
                let progress = min(1, abs(dragX) / max(1, pitch))

                HStack(spacing: rowSpacing) {
                    cover(for: song)
                    track(for: song, width: stripWidth)
                    controls
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .frame(width: geometry.size.width, height: barHeight)
                .clipShape(panelShape)
                .glassPanel(cornerRadius: barCornerRadius)
                // Subtle: a wide shadow visually widens the capsule past the
                // tab bar's edges, which is exactly what it must not do.
                .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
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
                // A new song replaces this block instead of editing it, which
                // is what gives the cross-fade.
                .id(song.id)
                .transition(.opacity)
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

    private var controls: some View {
        HStack(spacing: buttonSpacing) {
            controlButton(
                icon: player.isPlaying ? "pause.fill" : "play.fill",
                label: player.isPlaying ? "暂停" : "播放"
            ) {
                player.togglePlayPause()
            }

            controlButton(icon: "forward.fill", label: "下一首") {
                // Same cross-fade as a swipe, so the two ways of skipping feel
                // like one gesture.
                withAnimation(Self.crossfade) {
                    player.next()
                }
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

    /// The switch: a cross-fade, no travel. Short and eased so the bar never
    /// looks like it is catching up with the finger after release.
    private static let crossfade = Animation.easeInOut(duration: 0.24)

    /// Share of the track a drag has to cover to commit, and how far it may be
    /// pulled before that.
    private static let snapRatio: CGFloat = 0.22
    private static let dragLimitRatio: CGFloat = 0.45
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
                    commit(forward: true)
                } else if horizontal > threshold || predicted > predictedLimit {
                    commit(forward: false)
                } else {
                    withAnimation(Self.crossfade) {
                        dragX = 0
                    }
                }
            }
    }

    private func resetDragState() {
        dragAxis = nil
        dragX = 0
    }

    /// One transaction for the whole switch: the track returns to centre and the
    /// song changes at the same time, so the outgoing title fades out on its way
    /// in while the incoming one fades in. Nothing is written state-twice, so
    /// there is no second frame to jolt.
    private func commit(forward: Bool) {
        let hasNeighbour = forward
            ? player.nextQueueSong != nil
            : player.previousQueueSong != nil
        guard hasNeighbour else {
            withAnimation(Self.crossfade) {
                dragX = 0
            }
            return
        }

        withAnimation(Self.crossfade) {
            dragX = 0
            if forward {
                player.next()
            } else {
                player.previous(restartCurrent: false)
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
