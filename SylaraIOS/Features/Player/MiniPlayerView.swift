import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    @State private var dragOffset: CGFloat = 0

    /// Supplied by `RootView`, which reads it from the real tab bar so the two
    /// bars line up on every device and OS.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

    /// The artwork takes whatever height is left, so the card fills the bar
    /// exactly; only the vertical padding is fixed.
    private var artworkSide: CGFloat { max(32, barHeight - 12) }
    private let cardPadding: CGFloat = 6

    /// Fully rounded, like the tab bar: a capsule when the height is small
    /// enough relative to the width, which it always is here.
    private var barCornerRadius: CGFloat { barHeight / 2 }

    /// Distance between two bars in the strip. It is wider than the bar so the
    /// neighbouring bars sit fully off screen instead of showing a sliver next
    /// to the rounded corners.
    private let pagePitchOverhang: CGFloat = 44

    /// Explicit because the private stored properties below would otherwise
    /// make the synthesised memberwise initialiser private too.
    init(barHeight: CGFloat = LayoutMetrics.miniPlayerHeight, openPlayer: @escaping () -> Void) {
        self.barHeight = barHeight
        self.openPlayer = openPlayer
    }

    var body: some View {
        if let song = player.currentSong {
            GeometryReader { geometry in
                let width = geometry.size.width
                let pitch = width + pagePitchOverhang
                let next = player.nextQueueSong
                let previous = player.previousQueueSong
                let offset = min(pitch, max(-pitch, dragOffset))
                let previousX = -pitch + offset
                let nextX = pitch + offset

                ZStack {
                    // All three slots are always built, even at the ends of the
                    // queue. Dropping a branch changes the structural identity
                    // of the slots after it, which used to make the bar being
                    // animated appear as a brand new view — and a brand new
                    // view does not inherit the running animation, so it landed
                    // in place instead of sliding there.
                    card(for: previous ?? song, isCurrent: false)
                        .offset(x: previousX)
                        .scaleEffect(cardScale(at: previousX, pitch: pitch))
                        .opacity(previous == nil ? 0 : cardOpacity(at: previousX, pitch: pitch))

                    card(for: next ?? song, isCurrent: false)
                        .offset(x: nextX)
                        .scaleEffect(cardScale(at: nextX, pitch: pitch))
                        .opacity(next == nil ? 0 : cardOpacity(at: nextX, pitch: pitch))

                    card(for: song, isCurrent: true)
                        .offset(x: offset)
                        // Style depends on position only, so a bar taking over
                        // the current role at the same x looks exactly the same.
                        .scaleEffect(cardScale(at: offset, pitch: pitch))
                        .opacity(cardOpacity(at: offset, pitch: pitch))
                        .gesture(dragGesture(width: width))
                }
                .frame(width: width, height: barHeight)
                // The neighbouring bars slide in *through* the glass, not over
                // the wallpaper beside it, so the strip is clipped to the same
                // capsule the card is drawn in.
                .clipShape(
                    RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous)
                )
            }
            .frame(height: barHeight)
            // A cancelled gesture never calls `onEnded`, whose `defer` is the only
            // thing that clears the axis. Without this the axis could stay locked
            // on `.vertical` and the page-turn strip became permanently
            // unswipeable for the lifetime of the view.
            .onDisappear { resetDragState() }
        }
    }

    // MARK: - Cards

    private func card(for song: Song, isCurrent: Bool) -> some View {
        HStack(spacing: Sp.s + 1) {
            HStack(spacing: Sp.s + 1) {
                ArtworkView(song: song, cornerRadius: Rd.chip, maxSide: 200)
                    .frame(width: artworkSide, height: artworkSide)

                VStack(alignment: .leading, spacing: 2) {
                    Text(leadingLine(for: song, isCurrent: isCurrent))
                        .font(Ty.caption.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.86))
                        .lineLimit(1)
                    Text("\(song.title) · \(song.displayArtist)")
                        .font(Ty.caption2.weight(.semibold))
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
            .minimumHitTarget()
            .accessibilityLabel(isCurrent && player.isPlaying ? "暂停" : "播放")
            // The neighbouring cards are inert (see `allowsHitTesting` below), but
            // they are still built, so without this VoiceOver could focus an
            // off-screen "播放" button that does nothing.
            .accessibilityHidden(!isCurrent)
        }
        // The bar is a capsule, so its left and right edges curve inwards by
        // most of the corner radius. A symmetric inset of 6 left the artwork
        // hanging outside the glass, so the content clears the curve instead.
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, cardPadding)
        // Belt and braces: nothing in the card may be drawn outside the glass.
        .clipShape(RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous))
        .glassPanel(cornerRadius: barCornerRadius)
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .contentShape(Rectangle())
        .allowsHitTesting(isCurrent)
    }

    // MARK: - Gesture

    /// One curve for every settle, so a cancelled flick and a completed turn
    /// do not feel like two different interactions.
    ///
    /// Critically damped: a bar that has arrived has to stop. At
    /// `dampingFraction: 0.82` the curve oscillated past its target, which was
    /// one source of the little rebound — but only one, so the commit itself
    /// had to change too (see `turnPage`).
    private static let settleSpring = Animation.spring(
        response: 0.32,
        dampingFraction: 1
    )

    /// How far the bar is from resting (0) to one full page away (1).
    private func turnProgress(at x: CGFloat, pitch: CGFloat) -> CGFloat {
        min(1, abs(x) / max(1, pitch))
    }

    /// Style depends on **where** a bar sits, never on whether it is the current
    /// one. That matters at the instant the song changes: the incoming bar takes
    /// over at the same x with the same scale and opacity, so the swap is
    /// invisible and nothing has to animate afterwards.
    ///
    /// Helpers with explicitly typed intermediates: mixing a `CGFloat` progress
    /// with untyped numeric literals inside `.opacity(Double)` is ambiguous
    /// under Swift 5, so every value here has one unambiguous type.
    private func cardScale(at x: CGFloat, pitch: CGFloat) -> CGFloat {
        let progress: CGFloat = turnProgress(at: x, pitch: pitch)
        return 1 - 0.10 * progress
    }

    private func cardOpacity(at x: CGFloat, pitch: CGFloat) -> Double {
        let progress: Double = Double(turnProgress(at: x, pitch: pitch))
        return 1 - 0.70 * progress
    }

    /// One set of ratios for the whole gesture. The clamp limit and the commit
    /// threshold used to disagree, so a card dragged past the point where it
    /// already looked settled could still snap back.
    private static let snapRatio: CGFloat = 0.28
    private static let dragLimitRatio: CGFloat = 0.55
    private static let predictedRatio: CGFloat = 0.45

    /// Direction the drag is going, decided once on the first move.
    ///
    /// The handler used to return early on a vertical drag, but only after the
    /// gesture had already been claimed, so a vertical swipe over the strip felt
    /// stuck. Deciding the axis once and handing vertical drags back to the
    /// parent keeps scrolling and the page turn from fighting.
    @State private var dragAxis: DragAxis?

    private enum DragAxis {
        case horizontal
        case vertical
    }

    private func dragGesture(width: CGFloat) -> some Gesture {
        let threshold = width * Self.snapRatio
        let limit = width * Self.dragLimitRatio
        let predictedLimit = width * Self.predictedRatio

        return DragGesture(minimumDistance: 8)
            .onChanged { value in
                if dragAxis == nil {
                    // A previous gesture may have been cancelled mid-drag, before
                    // its `onEnded` could settle the strip. Starting a new one from
                    // whatever offset was left behind made the strip jump.
                    if dragOffset != 0, value.translation == .zero {
                        dragOffset = 0
                    }
                    dragAxis = abs(value.translation.width) > abs(value.translation.height)
                        ? .horizontal
                        : .vertical
                }
                guard dragAxis == .horizontal else { return }
                dragOffset = clamped(
                    value.translation.width,
                    limit: limit,
                    hasNext: player.nextQueueSong != nil,
                    hasPrevious: player.previousQueueSong != nil
                )
            }
            .onEnded { value in
                defer { dragAxis = nil }
                guard dragAxis == .horizontal else { return }
                let horizontal = value.translation.width
                let predicted = value.predictedEndTranslation.width
                if horizontal < -threshold || predicted < -predictedLimit {
                    turnPage(width: width, forward: true)
                } else if horizontal > threshold || predicted > predictedLimit {
                    turnPage(width: width, forward: false)
                } else {
                    withAnimation(Self.settleSpring) {
                        dragOffset = 0
                    }
                }
            }
    }

    private func resetDragState() {
        dragAxis = nil
        dragOffset = 0
    }

    /// Finishes the page turn without ever moving the strip twice.
    ///
    /// The previous version slid to `±pitch`, and only in the animation's
    /// completion did it switch songs and reset the offset. That is two state
    /// commits for one movement: any drift between the end of the animation and
    /// the completion — a spring tail, a frame landing early, a view re-created
    /// at a new identity — showed up as the card rebounding a little *after* it
    /// had already arrived. Critically damping the spring did not remove it,
    /// because the bounce was never the spring.
    ///
    /// Now the song switches first, inside the same transaction that shifts the
    /// strip by exactly one page. The incoming bar therefore starts at the very
    /// spot it is already drawn at, and a single spring carries everything to
    /// rest. There is no follow-up commit, so there is nothing left to bounce.
    private func turnPage(width: CGFloat, forward: Bool) {
        let pitch = width + pagePitchOverhang
        let hasNeighbour = forward
            ? player.nextQueueSong != nil
            : player.previousQueueSong != nil
        guard hasNeighbour else {
            withAnimation(Self.settleSpring) {
                dragOffset = 0
            }
            return
        }

        let start = dragOffset
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if forward {
                player.next()
            } else {
                player.previous(restartCurrent: false)
            }
            // One page of compensation, so the new current bar keeps the exact
            // position the incoming bar had a frame earlier.
            dragOffset = forward ? start + pitch : start - pitch
        }

        // The spring has to start from the compensated offset, and SwiftUI only
        // sees one value per run loop turn: setting both in the same turn would
        // animate from the pre-swap offset and drag the new bar in from the
        // wrong side. One pass later the compensation is on screen — at exactly
        // the position the incoming bar already occupied, so that frame is
        // invisible — and the settle starts from there.
        DispatchQueue.main.async {
            withAnimation(Self.settleSpring) {
                dragOffset = 0
            }
        }
    }

    private func clamped(
        _ translation: CGFloat,
        limit: CGFloat,
        hasNext: Bool,
        hasPrevious: Bool
    ) -> CGFloat {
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
