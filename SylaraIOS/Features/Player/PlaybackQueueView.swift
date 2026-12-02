import SwiftUI
import UIKit

struct PlaybackQueueView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            PlaybackQueueContent()
                .background(.ultraThinMaterial)
                .navigationTitle("播放队列")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        // This panel is presented over the player, which is always dark. Without
        // this, a standalone push of the queue rendered white text on a light
        // background.
        .preferredColorScheme(.dark)
    }
}

struct PlaybackQueueContent: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(AppSettings.self) private var settings
    var showsNowPlayingHeader = true

    @State private var draggingID: UUID?
    @State private var dragOrigin: Int?
    @State private var dragTarget: Int?
    @State private var dragTranslation: CGFloat = 0
    /// Mirrors whether the drag gesture is live. It is owned by the gesture, so
    /// SwiftUI clears it whenever the gesture ends **or is cancelled** — the
    /// state above is reset from this, which is what keeps a cancelled drag
    /// from leaving the list scroll-disabled for the rest of the session.
    @GestureState private var dragInProgress = false

    /// Rows are one fixed height, which is what makes the drag arithmetic and
    /// the gap-opening exact — no measuring, no per-row offsets to reconcile.
    private static let rowHeight: CGFloat = 56
    private static let dragSpace = "queueRows"

    /// Text colour for this panel. It follows the user's player colour setting so
    /// changing it also applies here, instead of the panel hard-coding white.
    private var textColor: Color { settings.playerTextColor }
    private var upcoming: [QueueEntry] { player.upcomingEntries }

    var body: some View {
        // A plain scroll view with fixed-height rows instead of a `List` in
        // edit mode.
        //
        // The system list brought three things this panel does not want: an
        // 11 pt inset above and below every row (the "接下来" list read as
        // double-spaced), a reorder handle on the trailing edge, and an opaque
        // white platter behind the row while it was being dragged. None of the
        // three can be turned off through the `List` API, so the drag is done
        // here: neighbours slide by one row height while the finger is down,
        // and the move is committed once on release. Committing at the end is
        // deliberate — mutating the queue mid-drag rebuilds every row's
        // identity and the animation stutters.
        ScrollView {
            VStack(spacing: 0) {
                if showsNowPlayingHeader {
                    nowPlayingHeader
                        .padding(.bottom, Sp.s)
                }

                modeControls
                queueSection
            }
            .padding(.horizontal, Sp.playerGutter - Sp.xs)
            .padding(.bottom, Sp.xxl)
            .coordinateSpace(name: Self.dragSpace)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        // The page must not scroll under the finger that is reordering a row.
        // Turning this on is only safe because the gesture state above clears
        // the flag on cancellation as well as on release.
        .scrollDisabled(draggingID != nil)
        .onChange(of: dragInProgress) { _, active in
            guard !active, draggingID != nil else { return }
            resetDrag()
        }
        .onDisappear { resetDrag() }
    }

    @ViewBuilder
    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("接下来")
                    .font(.headline)
                    .foregroundStyle(textColor)
                Spacer()
                if upcoming.count > 1 {
                    Text("长按拖动排序")
                        .font(.caption2)
                        .foregroundStyle(textColor.opacity(0.5))
                }
            }
            .padding(.horizontal, Sp.xs)
            .padding(.top, Sp.l)
            .padding(.bottom, Sp.s)

            if player.queue.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "播放队列为空",
                    message: "从资料库选一首歌开始播放。",
                    compact: true
                )
            } else if upcoming.isEmpty {
                // Nothing follows. That is the truth in two different
                // situations, and saying which one it is saves the reader from
                // wondering whether the list failed to load.
                EmptyStateView(
                    icon: player.repeatMode == .one ? "repeat.1" : "checkmark.circle",
                    title: player.repeatMode == .one ? "单曲循环中" : "已是最后一首",
                    message: player.repeatMode == .one
                        ? "这首会一直重复，不会自动切下一首。"
                        : (player.queue.count <= 1
                            ? "队列里只有这一首。"
                            : "队列中后面没有其他歌曲了。"),
                    compact: true
                )
            } else {
                let entries = upcoming
                VStack(spacing: 0) {
                    ForEach(Array(entries.indices), id: \.self) { index in
                        row(entries[index], index: index, count: entries.count)
                    }
                }
            }
        }
    }

    /// A row in "接下来". It renders only songs still to come — the current
    /// song has its own header above.
    private func row(_ entry: QueueEntry, index: Int, count: Int) -> some View {
        let isDragging = draggingID == entry.id
        return HStack(spacing: LayoutMetrics.songRowSpacing) {
            ArtworkView(song: entry.song, cornerRadius: 9)
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.song.title)
                    .font(Ty.rowTitle)
                    .foregroundStyle(textColor.opacity(isDragging ? 1 : 0.9))
                    .lineLimit(1)
                Text(entry.song.displayArtist)
                    .font(Ty.rowSubtitle)
                    .foregroundStyle(textColor.opacity(0.62))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Sp.xs)
        .frame(height: Self.rowHeight)
        // A translucent lift instead of the list's white platter: the panel is
        // glass over the artwork and a white card broke the colour of the
        // whole screen.
        .background {
            RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                .fill(isDragging ? Color.primary.opacity(0.12) : Color.clear)
        }
        .offset(y: verticalOffset(index: index, id: entry.id))
        .zIndex(isDragging ? 1 : 0)
        .contentShape(Rectangle())
        .gesture(dragGesture(entry: entry, index: index, count: count))
    }

    private func dragGesture(entry: QueueEntry, index: Int, count: Int) -> some Gesture {
        // A hold is required before anything moves: a plain swipe has to scroll
        // the list, not reorder it. The row only lifts when the press has been
        // held, and the lift is what fires the haptic.
        LongPressGesture(minimumDuration: 0.32, maximumDistance: 10)
            .sequenced(before: DragGesture(
                minimumDistance: 0,
                coordinateSpace: .named(Self.dragSpace)
            ))
            .updating($dragInProgress) { value, state, _ in
                switch value {
                case .first(true), .second(true, _):
                    state = true
                default:
                    break
                }
            }
            .onChanged { value in
                switch value {
                case .first(true):
                    beginDrag(entry: entry, index: index)
                case .second(true, let drag):
                    beginDrag(entry: entry, index: index)
                    guard let drag else { return }
                    dragTranslation = drag.translation.height
                    let steps = Int((drag.translation.height / Self.rowHeight).rounded())
                    let target = min(max(index + steps, 0), max(count - 1, 0))
                    guard target != dragTarget else { return }
                    // Only the neighbours' shift is animated. The dragged row
                    // follows the finger frame by frame, and the commit on
                    // release runs outside any animation so the list cannot
                    // slide on for a beat after the drop.
                    withAnimation(.easeOut(duration: 0.16)) {
                        dragTarget = target
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                endDrag()
            }
    }

    private func beginDrag(entry: QueueEntry, index: Int) {
        guard draggingID != entry.id else { return }
        draggingID = entry.id
        dragOrigin = index
        dragTarget = index
        dragTranslation = 0
        // The one piece of feedback that says "this row is now held, you can
        // move it" — without it the lift is easy to miss on a dark panel.
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func endDrag() {
        guard let origin = dragOrigin else {
            resetDrag()
            return
        }
        let target = dragTarget ?? origin
        let canMove = origin != target && upcoming.indices.contains(origin)
        // The rows are already sitting where the move puts them, so resetting
        // the drag offsets here is invisible — the row lands on its new slot in
        // the same frame.
        resetDrag()
        guard canMove else { return }
        player.moveUpcomingSongs(
            fromOffsets: IndexSet(integer: origin),
            toOffset: target > origin ? target + 1 : target
        )
    }

    private func resetDrag() {
        draggingID = nil
        dragOrigin = nil
        dragTarget = nil
        dragTranslation = 0
    }

    private func verticalOffset(index: Int, id: UUID) -> CGFloat {
        guard let draggingID, let origin = dragOrigin, let target = dragTarget else { return 0 }
        if id == draggingID { return dragTranslation }
        if origin < target, index > origin, index <= target { return -Self.rowHeight }
        if origin > target, index >= target, index < origin { return Self.rowHeight }
        return 0
    }

    @ViewBuilder
    private var nowPlayingHeader: some View {
        if let song = player.currentSong {
            HStack(spacing: Sp.l) {
                ArtworkView(song: song, cornerRadius: Rd.card)
                    .frame(width: 68, height: 68)
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

                VStack(alignment: .leading, spacing: Sp.xs) {
                    Text(song.title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(textColor)
                        .lineLimit(2)
                    Text(song.displayArtist)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(textColor.opacity(0.72))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Sp.xs)
        } else {
            Text("当前没有正在播放的歌曲")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The mode picker reads as a choice, not as four peer buttons.
    private var modeControls: some View {
        HStack(spacing: Sp.s) {
            Menu {
                Picker("播放模式", selection: binding(for: player.playbackMode)) {
                    ForEach(PlaybackMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.icon).tag(mode)
                    }
                }
            } label: {
                controlLabel(
                    icon: player.playbackMode.icon,
                    title: playbackModeTitle,
                    highlighted: player.playbackMode != .sequential
                )
            }
            .buttonStyle(.plain)

            Button {
                player.cycleRepeatMode()
            } label: {
                controlLabel(
                    icon: player.repeatMode.icon,
                    title: repeatModeTitle,
                    highlighted: player.repeatMode != .off
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.repeatMode.title)
        }
        .padding(.horizontal, Sp.xs)
        .padding(.vertical, Sp.xs)
    }

    private var playbackModeTitle: String {
        switch player.playbackMode {
        case .sequential: return "按顺序"
        case .random: return "随机"
        }
    }

    private var repeatModeTitle: String {
        switch player.repeatMode {
        case .off: return "不循环"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }

    private func binding(for mode: PlaybackMode) -> Binding<PlaybackMode> {
        Binding(
            get: { mode },
            set: { player.playbackMode = $0 }
        )
    }

    private func controlLabel(icon: String, title: String, highlighted: Bool) -> some View {
        HStack(spacing: Sp.xs + 2) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .opacity(0.6)
        }
        .padding(.horizontal, Sp.l)
        .frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(highlighted ? textColor : textColor.opacity(0.72))
        .background(
            highlighted ? textColor.opacity(0.16) : textColor.opacity(0.06),
            in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
        )
        .contentShape(Rectangle())
    }
}

private extension RepeatMode {
    var shortTitle: String {
        switch self {
        case .off: return "循环"
        case .all: return "列表"
        case .one: return "单曲"
        }
    }
}
