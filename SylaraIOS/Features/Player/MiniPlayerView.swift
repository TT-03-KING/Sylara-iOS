import SwiftUI

/// The bar that floats above the tab bar.
///
/// The song information lives in a real horizontal pager — one page per song,
/// clipped between the artwork and the controls — instead of being slid by a
/// hand-written drag. That is deliberate: UIKit's scroll view already owns the
/// deceleration curve, the rubber band, the 60/120Hz touch tracking and, most
/// importantly, the ability to interrupt a swipe cleanly. A `DragGesture`
/// driven by `@State` did none of that: it can be cancelled without ever
/// calling `onEnded`, which left the strip frozen half way.
///
/// The bar itself never moves and never scales. Only the pager's content offset
/// changes while a finger is down, which is a plain layer transform.
struct MiniPlayerView: View {
    @Environment(AudioPlayerService.self) private var player
    let openPlayer: () -> Void

    /// Supplied by `RootView` from the real tab bar, so the two bars line up.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

    /// Pager position and its pending commit, held **outside** `@State` on
    /// purpose.
    ///
    /// Every write the scroll view makes to its position binding used to be a
    /// `@State` change: that re-evaluated the whole bar and made
    /// `scrollPosition` re-apply the position while the system was still
    /// decelerating. The result was the small tail that kept moving after the
    /// text had already arrived. A plain class is not observed, so the scroll's
    /// own callbacks invalidate nothing.
    private final class PagerPosition {
        var value: UUID?
        var commitTask: Task<Void, Never>?
        /// Captured from `ScrollViewReader` so the bar can ask the pager to
        /// scroll without the pager itself watching the player. Watching it
        /// meant every song change rebuilt the scroll view, and a rebuilt scroll
        /// view re-applies its position — the last little settle after a swipe.
        var scrollTo: ((UUID) -> Void)?
    }

    @State private var position = PagerPosition()

    private var artworkSide: CGFloat { max(26, barHeight - 14) }
    private var artworkRadius: CGFloat { artworkSide * 0.24 }
    private var barCornerRadius: CGFloat { barHeight / 2 }

    private let leadingPadding: CGFloat = 16
    /// Wider than the leading side: the two control glyphs need room before the
    /// capsule starts curving back in.
    private let trailingPadding: CGFloat = 22
    private let rowSpacing: CGFloat = 10
    /// Empty space at the end of a page, i.e. the gap to the next song's line.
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

    /// Falls back to the playing song, so the pager opens on the right page
    /// without a first-frame jump to the head of the queue. Writes land in the
    /// box and schedule a commit — never in `@State`, so a swipe invalidates
    /// nothing while it is in flight.
    private var pagerPosition: Binding<UUID?> {
        Binding(
            // Deliberately does not fall back to the player: reading it here
            // would make the scroll view depend on the playing song, so every
            // song change would rebuild it and re-apply its position. The
            // initial page is set once, in `onAppear`.
            get: { position.value },
            set: { newValue in
                guard position.value != newValue else { return }
                position.value = newValue
                scheduleCommit(for: newValue)
            }
        )
    }

    var body: some View {
        if let song = player.currentSong {
            GeometryReader { geometry in
                let stripWidth = max(
                    40,
                    geometry.size.width - leadingPadding - trailingPadding
                        - artworkSide - controlsWidth - rowSpacing * 2
                )

                HStack(spacing: rowSpacing) {
                    cover(for: song)
                    pager(width: stripWidth)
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
            }
            .frame(height: barHeight)
            .onChange(of: player.currentSong?.id) { _, newValue in
                followPlaying(newValue)
            }
            .onDisappear { position.commitTask?.cancel() }
        }
    }

    // MARK: - Pieces

    /// Fixed on purpose: the cover is the left edge of the pager, so it holds
    /// still while the information slides, and cross-fades when the song does.
    private func cover(for song: Song) -> some View {
        ZStack {
            ArtworkView(song: song, cornerRadius: artworkRadius, maxSide: 200)
                .id(song.id)
                .transition(.opacity)
                .clipShape(RoundedRectangle(cornerRadius: artworkRadius, style: .continuous))
        }
        .frame(width: artworkSide, height: artworkSide)
        .animation(Self.crossfade, value: song.id)
        .accessibilityHidden(true)
    }

    private func pager(width: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    // Each page owns its "am I the playing song" check, so this
                    // scroll view never reads the player. A body that did would
                    // rebuild on every song change, and a rebuilt scroll view
                    // re-applies its position — the settle that arrived a beat
                    // after the swipe had already finished.
                    ForEach(player.queue) { item in
                        PageView(
                            song: item,
                            width: width,
                            barHeight: barHeight,
                            stripGap: stripGap,
                            openPlayer: openPlayer
                        )
                        .id(item.id)
                    }
                }
                .scrollTargetLayout()
            }
            // Aligned to each page's own geometry rather than to the container.
            // Container paging recomputes the target from the lift-off position
            // and velocity, so a page that is already 90% across still got a
            // separate little correction at the end.
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: pagerPosition)
            .scrollIndicators(.hidden)
            .frame(width: width, height: barHeight)
            // Programmatic scrolling goes through the reader instead of the
            // position binding: writing that binding is what used to re-drive
            // the scroll a frame after it had already settled.
            .onAppear {
                position.scrollTo = { id in
                    withAnimation(Self.crossfade) {
                        proxy.scrollTo(id, anchor: .leading)
                    }
                }
                // Opening page: the song that is already playing, so the bar
                // does not start at the head of the queue and slide across.
                if position.value == nil, let current = player.currentSong?.id {
                    position.value = current
                    DispatchQueue.main.async {
                        proxy.scrollTo(current, anchor: .leading)
                    }
                }
            }
        }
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
                // The pager follows the player, not the other way round, so this
                // animates the page across as well.
                player.next()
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

    // MARK: - Committing

    /// Cover cross-fade, and how long a pager has to sit still before the swipe
    /// counts as a choice. Longer than the snap takes, so the song — and with it
    /// every page's "is this the playing song" flag — never changes while the
    /// pager is still decelerating. A commit landing mid-snap used to flip the
    /// outgoing line's text, which is the second, smaller movement that was
    /// visible at the end of a swipe.
    private static let crossfade = Animation.easeInOut(duration: 0.22)
    private static let commitDelay: UInt64 = 320_000_000

    /// Plays whatever page the pager settled on.
    ///
    /// Debounced on purpose: during a flick the scroll position can pass through
    /// several songs, and playing each one would stutter the audio. The task is
    /// replaced on every change, so only the final page commits.
    private func scheduleCommit(for id: UUID?) {
        position.commitTask?.cancel()
        // No player read here: this runs while the scroll view is updating, and
        // touching an observed property there would tie the scroll view to the
        // song again. The task itself re-checks.
        guard let id else { return }

        position.commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.commitDelay)
            guard !Task.isCancelled, id != player.currentSong?.id else { return }

            // One step either way keeps the queue's own rules — random mode
            // decides the next song, and `next()` must be the one that asks it.
            if id == player.nextQueueSong?.id {
                player.next()
            } else if id == player.previousQueueSong?.id {
                player.previous(restartCurrent: false)
            } else if let index = player.queue.firstIndex(where: { $0.id == id }) {
                player.playQueueIndex(index)
            }
        }
    }

    /// Keeps the pager on the playing song when the change came from somewhere
    /// else — the next button, the lock screen, or a track ending.
    private func followPlaying(_ id: UUID?) {
        guard let id, id != position.value else { return }
        // A swipe that has not committed yet must not fire after the player has
        // already moved somewhere else.
        position.commitTask?.cancel()
        position.value = id
        position.scrollTo?(id)
    }

    // MARK: - Content
}

/// One song page of the bar's pager.
///
/// It owns the "am I the playing song" check so the scroll view above never
/// reads the player: a scroll view whose body depends on the player is rebuilt
/// on every song change, and a rebuilt scroll view re-applies its position —
/// the little settle that used to show up a beat after a swipe finished.
private struct PageView: View {
    @Environment(AudioPlayerService.self) private var player
    let song: Song
    let width: CGFloat
    let barHeight: CGFloat
    let stripGap: CGFloat
    let openPlayer: () -> Void

    /// Written out because a private stored property would otherwise make the
    /// synthesised initialiser private to this type.
    init(song: Song, width: CGFloat, barHeight: CGFloat, stripGap: CGFloat, openPlayer: @escaping () -> Void) {
        self.song = song
        self.width = width
        self.barHeight = barHeight
        self.stripGap = stripGap
        self.openPlayer = openPlayer
    }

    private var isCurrent: Bool { player.currentSong?.id == song.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            PageHeadline(song: song, isCurrent: isCurrent)
            Text("\(song.title) · \(song.displayArtist)")
                .font(Ty.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: max(0, width - stripGap), height: barHeight, alignment: .leading)
        .frame(width: width, height: barHeight, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: openPlayer)
        // Every page is built, so VoiceOver would otherwise read the whole
        // queue from the bar. Only the playing one is exposed.
        .accessibilityHidden(!isCurrent)
    }
}

/// First line of a pager page: the playing lyric while this song is playing,
/// its album name otherwise.
///
/// Deliberately a separate view. The lyric line changes several times a second
/// during playback, and when the bar read it directly every one of those ticks
/// re-evaluated the whole pager — including its scroll position — which is what
/// kept nudging a swipe while it was still settling.
private struct PageHeadline: View {
    @Environment(AudioPlayerService.self) private var player
    let song: Song
    let isCurrent: Bool

    /// Written out because a private stored property would otherwise make the
    /// synthesised initialiser private to this type.
    init(song: Song, isCurrent: Bool) {
        self.song = song
        self.isCurrent = isCurrent
    }

    var body: some View {
        Text(text)
            .font(Ty.caption.weight(.medium))
            .foregroundStyle(.primary.opacity(0.86))
            .lineLimit(1)
            // The line changes twice for different reasons: the lyric advances,
            // and a page that has just become the playing one swaps its album
            // name for the lyric. That second swap lands right after a swipe has
            // settled, and as a hard cut it reads as the last little tail of the
            // motion. Cross-fading makes it read as the line settling.
            .contentTransition(.opacity)
            .animation(.easeInOut(duration: 0.16), value: text)
    }

    /// Stays on the album name while lyrics are still loading, instead of
    /// claiming that the song has none.
    private var text: String {
        guard isCurrent, let line = currentLyricText else { return song.displayAlbum }
        return line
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
