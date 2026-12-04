import SwiftUI

/// One duration shared by every cross-fade and programmatic page move in the
/// bar, so a swipe, the next button and the cover fade all move in step.
private let miniPlayerCrossfade = Animation.easeInOut(duration: 0.3)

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
    @Environment(AppSettings.self) private var settings
    let openPlayer: () -> Void

    /// 封面的共享几何命名空间。由 `RootView` 传入：打开/关闭播放页时封面在
    /// 迷你条与播放页之间"飞行"。`nil` = 不参与（比如没有覆盖层的调用方）。
    var coverNamespace: Namespace.ID? = nil
    /// 本实例是否是几何源。五个 tab 各有一个迷你条，但只有当前 tab 才能做源，
    /// 否则多个源会打架。
    var coverIsSource: Bool = true

    /// Supplied by `RootView` from the real tab bar, so the two bars line up.
    var barHeight: CGFloat = LayoutMetrics.miniPlayerHeight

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
    init(
        barHeight: CGFloat = LayoutMetrics.miniPlayerHeight,
        coverNamespace: Namespace.ID? = nil,
        coverIsSource: Bool = true,
        openPlayer: @escaping () -> Void
    ) {
        self.barHeight = barHeight
        self.coverNamespace = coverNamespace
        self.coverIsSource = coverIsSource
        self.openPlayer = openPlayer
    }

    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: barCornerRadius, style: .continuous)
    }

    /// The chosen finish, resolved against what this system can actually draw.
    ///
    /// The preference is stored even on iOS 17–25 (it travels in the settings
    /// file), so an unsupported system has to degrade instead of drawing
    /// nothing: it keeps the frosted panel.
    private var panelStyle: GlassPanelStyle {
        guard settings.miniPlayerMaterial == .liquidGlass,
              PlayerPanelMaterial.supportsLiquidGlass else {
            return .frosted
        }
        return .liquidGlass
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
                    MiniPlayerPager(
                        width: stripWidth,
                        barHeight: barHeight,
                        stripGap: stripGap,
                        queue: player.queue,
                        playingID: song.id,
                        openPlayer: openPlayer,
                        commit: commitSwipe
                    )
                    controls
                }
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .frame(width: geometry.size.width, height: barHeight)
                .clipShape(panelShape)
                .glassPanel(cornerRadius: barCornerRadius, style: panelStyle)
                // Subtle: a wide shadow visually widens the capsule past the
                // tab bar's edges, which is exactly what it must not do. Liquid
                // Glass casts its own soft lift, so the manual shadow is dialled
                // back rather than doubled.
                .shadow(
                    color: .black.opacity(panelStyle == .liquidGlass ? 0.08 : 0.14),
                    radius: panelStyle == .liquidGlass ? 12 : 10,
                    y: panelStyle == .liquidGlass ? 6 : 5
                )
            }
            .frame(height: barHeight)
        }
    }

    // MARK: - Pieces

    /// Fixed on purpose: the cover is the left edge of the pager, so it holds
    /// still while the information slides, and cross-fades when the song does.
    private func cover(for song: Song) -> some View {
        let base = ZStack {
            ArtworkView(song: song, cornerRadius: artworkRadius, maxSide: 200)
                .id(song.id)
                .transition(.opacity)
                .clipShape(RoundedRectangle(cornerRadius: artworkRadius, style: .continuous))
        }
        .frame(width: artworkSide, height: artworkSide)
        .animation(miniPlayerCrossfade, value: song.id)
        return Group {
            if let coverNamespace {
                base.matchedGeometryEffect(
                    id: "sylara.playerCover",
                    in: coverNamespace,
                    isSource: coverIsSource
                )
            } else {
                base
            }
        }
        // 封面同样可以点开播放页：之前只有中间文字区有 tap 手势
        .contentShape(Rectangle())
        .onTapGesture(perform: openPlayer)
        .accessibilityLabel("打开播放页")
        .accessibilityAddTraits(.isButton)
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
                // The pager follows the player, not the other way round, so
                // this animates the page across as well.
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

    /// Plays whatever page the pager settled on.
    ///
    /// Called by the pager only after its own debounce, so during a flick the
    /// intermediate pages never reach here.
    private func commitSwipe(_ id: UUID) {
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

/// The song information pager of the mini bar.
///
/// The scroll position lives in `@State` here on purpose. Writing the
/// `.scrollPosition` binding inside a transaction is the documented animated
/// programmatic-scroll API, and it always carries the page across with the
/// given animation — unlike `ScrollViewReader.scrollTo`, which could be
/// applied without its animation when the scroll view was busy (mid-settle or
/// with the landing cell not yet built by the lazy stack), and read as an
/// instant teleport of the whole strip. The position state is private to this
/// child, so the scroll view's own writes never invalidate the bar around it.
private struct MiniPlayerPager: View {
    let width: CGFloat
    let barHeight: CGFloat
    let stripGap: CGFloat
    let queue: [Song]
    let playingID: UUID?
    let openPlayer: () -> Void
    let commit: (UUID) -> Void

    @State private var position: UUID?
    @State private var commitTask: Task<Void, Never>?
    /// Identity of the scroll view itself. Bumped for a *long-distance* jump
    /// (a tapped song that is not adjacent to the playing one, or a song from
    /// another playlist / search results): the whole pager is then replaced
    /// with a one-page slide transition instead of really scrolling across
    /// every page in between. Direction of the slide-in edge.
    @State private var insertEdge: Edge = .trailing
    @State private var pagerGeneration = UUID()

    /// How long a page must stay under the finger-free pager before the swipe
    /// counts as a choice. Tuned against the paging settle (~0.3s): commit
    /// earlier and the playback prep — audio load, artwork prefetch — lands
    /// *inside* the settle animation, which is the hitch a swipe shows and the
    /// next button never does. 250ms puts the heavy work just after the page
    /// has visually landed, at a latency the ear barely notices.
    private static let commitDelay: UInt64 = 250_000_000

    var body: some View {
        // The ZStack is deliberate: during a long-distance jump the outgoing
        // and the incoming pager coexist for the length of the slide, and they
        // must overlay — as siblings in a plain layout they would stack side
        // by side and break the bar's width for a frame.
        ZStack {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(queue) { item in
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
            // System paging physics: one clean motion per swipe, nothing ever
            // retargets or re-animates the page halfway — the same feel as the
            // system pagers.
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .frame(width: width, height: barHeight)
            // Long-distance jumps replace the whole pager so the move reads as
            // a single page slide, never a scroll past every page in between.
            .id(pagerGeneration)
            .transition(.asymmetric(
                insertion: .move(edge: insertEdge),
                removal: .move(edge: insertEdge == .trailing ? .leading : .trailing)
            ))
        }
        // Hard window: nothing the pager renders — pages mid-swipe, jumping
        // transitions, text cross-fades — may ever draw outside the capsule.
        .clipped()
        // Opening page: jump straight to the song that is already playing
        // instead of starting at the head of the queue.
        .onAppear {
            if position == nil { position = playingID }
        }
        .onDisappear { commitTask?.cancel() }
        .onChange(of: playingID, initial: true) { _, newID in
            guard let newID else { return }
            // The player has moved from somewhere else — the next button, the
            // lock screen, a track ending, or a tapped song. A swipe that has
            // not committed yet is moot now.
            commitTask?.cancel()
            guard position != newID else { return }
            guard let oldID = position else {
                position = newID
                return
            }
            let oldIndex = queue.firstIndex { $0.id == oldID }
            let newIndex = queue.firstIndex { $0.id == newID }
            if let oldIndex, let newIndex, abs(newIndex - oldIndex) == 1 {
                // Adjacent in the same queue: the real pager scroll already
                // looks like a one-page slide.
                withAnimation(miniPlayerCrossfade) { position = newID }
            } else {
                // Same queue, non-adjacent, or a song that is not in this
                // queue at all (another playlist, a search result): slide the
                // whole pager over as one page. A song behind the playing one
                // slides in from the leading edge, everything else — including
                // songs outside the queue — from the trailing edge.
                let forward: Bool
                if let oldIndex, let newIndex {
                    forward = newIndex > oldIndex
                } else {
                    forward = true
                }
                insertEdge = forward ? .trailing : .leading
                withAnimation(miniPlayerCrossfade) {
                    pagerGeneration = UUID()
                    position = newID
                }
            }
        }
        .onChange(of: position) { _, id in
            guard let id else { return }
            scheduleCommit(id)
        }
    }

    /// Debounced on purpose: during a flick the scroll position can pass
    /// through several songs, and playing each one would stutter the audio.
    /// The task is replaced on every change, so only the final page commits.
    /// Programmatic moves land on the playing song and no-op after the delay.
    private func scheduleCommit(_ id: UUID) {
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.commitDelay)
            guard !Task.isCancelled, id != playingID else { return }
            commit(id)
        }
    }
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
            // Cross-fade, but built by hand: `.contentTransition(.opacity)` is
            // a known flight risk — when the line changes inside the same
            // transaction that moves the page (a commit landing mid-swipe),
            // the system interpolates the old text's position to the new one
            // and the words visibly fly across the bar. Re-identifying the
            // view per line and fading opacity alone keeps every cross-fade
            // pinned to its own spot.
            .id(text)
            .transition(.opacity)
            .animation(.easeInOut(duration: 0.16), value: text)
    }

    /// Stays on the album name while lyrics are still loading, instead of
    /// claiming that the song has none.
    private var text: String {
        guard isCurrent, let line = currentLyricText else { return song.displayAlbum }
        return line
    }

    private var currentLyricText: String? {
        // The loaded document must belong to *this* song. Lyric loads are
        // asynchronous; without the ownership check, a song whose lyrics load
        // slowly could show the previous song's line under its own cover.
        //
        // The state check covers the moment a resync drops a stale document:
        // ownership and index are cleared together, and this keeps a half-
        // updated pair from painting one frame of the wrong song's words.
        guard player.lyricsState == .available,
              player.lyricsSongID == song.id,
              let index = player.currentLyricIndex,
              player.lyricsDocument.lines.indices.contains(index) else {
            return nil
        }
        let line = player.lyricsDocument.lines[index].text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }
}
