import SwiftUI

struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    @State private var dragOffset: CGFloat = 0

    /// Supplied by `RootView`, which reads it from the real tab bar so the two
    /// bars line up on every device and OS.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

    /// Artwork side and inner padding follow the bar height, so the card fills
    /// whatever height the bar ends up with instead of overflowing it.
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

                ZStack {
                    if let previous {
                        let x = -pitch + offset
                        card(for: previous, isCurrent: false)
                            .offset(x: x)
                            .scaleEffect(neighbourScale(at: x, pitch: pitch))
                            .opacity(neighbourOpacity(at: x, pitch: pitch))
                    }

                    if let next {
                        let x = pitch + offset
                        card(for: next, isCurrent: false)
                            .offset(x: x)
                            .scaleEffect(neighbourScale(at: x, pitch: pitch))
                            .opacity(neighbourOpacity(at: x, pitch: pitch))
                    }

                    card(for: song, isCurrent: true)
                        .offset(x: offset)
                        // The outgoing bar recedes as the incoming one grows
                        // into place: a plain horizontal slide read as a hard
                        // swap, especially on a short flick.
                        .scaleEffect(currentScale(offset: offset, pitch: pitch))
                        .opacity(currentOpacity(offset: offset, pitch: pitch))
                        .gesture(dragGesture(width: width))
                }
                .frame(width: width, height: barHeight)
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
        .padding(cardPadding)
        .glassPanel(cornerRadius: barCornerRadius)
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
        .contentShape(Rectangle())
        .allowsHitTesting(isCurrent)
    }

    // MARK: - Gesture

    /// One curve for every settle, so a cancelled flick and a completed turn
    /// do not feel like two different interactions.
    ///
    /// Critically damped on purpose. At `dampingFraction: 0.82` the spring
    /// overshot its target and came back, so a card that had slid all the way
    /// over visibly rebounded the other way before the song switched. With no
    /// oscillation there is nothing left to bounce.
    private static let settleSpring = Animation.spring(
        response: 0.32,
        dampingFraction: 1
    )

    /// How far the turn is from resting (0) to fully committed (1).
    private func turnProgress(offset: CGFloat, pitch: CGFloat) -> CGFloat {
        min(1, abs(offset) / max(1, pitch))
    }

    /// Helpers with explicitly typed intermediates: mixing a `CGFloat`
    /// progress with untyped numeric literals inside `.opacity(Double)` is
    /// ambiguous under Swift 5, so every value here has one unambiguous type.
    private func currentScale(offset: CGFloat, pitch: CGFloat) -> CGFloat {
        let progress: CGFloat = turnProgress(offset: offset, pitch: pitch)
        return 1 - 0.06 * progress
    }

    private func currentOpacity(offset: CGFloat, pitch: CGFloat) -> Double {
        let progress: Double = Double(turnProgress(offset: offset, pitch: pitch))
        return 1 - 0.40 * progress
    }

    private func neighbourScale(at x: CGFloat, pitch: CGFloat) -> CGFloat {
        let progress: CGFloat = turnProgress(offset: x, pitch: pitch)
        return 0.90 + 0.10 * (1 - progress)
    }

    private func neighbourOpacity(at x: CGFloat, pitch: CGFloat) -> Double {
        let progress: Double = Double(turnProgress(offset: x, pitch: pitch))
        return 0.30 + 0.70 * (1 - progress)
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

    /// Finishes the page turn: the neighbouring bar slides into place, and only
    /// then does the player switch songs, so the strip never jumps.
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

        withAnimation(Self.settleSpring) {
            dragOffset = forward ? -pitch : pitch
        } completion: {
            // Both changes have to land in the same frame. Doing them as two
            // separate assignments redrew once with the new song still sitting
            // at ±pitch (and scaled down / faded), then again at 0 — the little
            // jolt after the card had already slid fully into place.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dragOffset = 0
                if forward {
                    player.next()
                } else {
                    player.previous(restartCurrent: false)
                }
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
