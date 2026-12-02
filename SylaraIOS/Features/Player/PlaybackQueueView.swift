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
    /// Owned by the drag gesture, so SwiftUI clears it whenever the gesture
    /// ends **or is cancelled**. A cancelled drag used to leave `draggingID`
    /// set, which kept the list scroll-disabled for the rest of the session.
    @GestureState private var touchingContent = false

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
        // edit mode: the system list brought an 11 pt inset above and below
        // every row, a reorder handle on the trailing edge, and an opaque white
        // platter behind the row while it was dragged — none of which can be
        // turned off through the `List` API.
        //
        // Scrolling and reordering are deliberately two different gestures on
        // two different views. Rows carry only a *long press* (a press
        // recogniser does not block the scroll view's pan, so the list scrolls
        // exactly like it did before). The movement is tracked by one drag
        // gesture on the content, which does nothing unless a row has been
        // lifted by that long press.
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
            .simultaneousGesture(reorderGesture)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        // Only locked once a row is actually held, and `touchingContent` below
        // is what guarantees it is unlocked again even if the drag is cancelled.
        .scrollDisabled(draggingID != nil)
        .onChange(of: touchingContent) { _, touching in
            guard !touching, draggingID != nil else { return }
            // `endDrag` rather than a bare reset: if the gesture was cancelled
            // before `onEnded` ran, the move the user made still gets committed
            // instead of being thrown away.
            endDrag()
        }
        .onDisappear { resetDrag() }
    }

    /// Tracks the finger for the row that a long press lifted.
    ///
    /// Attached to the scroll content, not to a row, so it cannot compete with
    /// the scroll view for a normal swipe. `minimumDistance: 0` means it is
    /// already following the touch by the time the long press fires.
    private var reorderGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.dragSpace))
            .updating($touchingContent) { _, state, _ in
                state = true
            }
            .onChanged { value in
                guard draggingID != nil, let origin = dragOrigin else { return }
                let count = upcoming.count
                guard count > 0 else { return }
                dragTranslation = value.translation.height
                let steps = Int((value.translation.height / Self.rowHeight).rounded())
                let target = min(max(origin + steps, 0), count - 1)
                guard target != dragTarget else { return }
                // Only the neighbours' shift is animated. The dragged row
                // follows the finger frame by frame, and the commit on release
                // runs outside any animation so the list cannot slide on for a
                // beat after the drop.
                withAnimation(.easeOut(duration: 0.16)) {
                    dragTarget = target
                }
            }
            .onEnded { _ in
                guard draggingID != nil else { return }
                endDrag()
            }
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
                        row(entries[index], index: index)
                    }
                }
            }
        }
    }

    /// A row in "接下来". It renders only songs still to come — the current
    /// song has its own header above.
    private func row(_ entry: QueueEntry, index: Int) -> some View {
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
        // A hold lifts the row; movement is handled by `reorderGesture` on the
        // content. Keeping the press and the drag apart is what lets a normal
        // swipe scroll the list.
        .onLongPressGesture(minimumDuration: 0.32) {
            beginDrag(entry: entry, index: index)
        }
    }

    private func beginDrag(entry: QueueEntry, index: Int) {
        // One row at a time: a second finger must not take the drag over. A
        // cancelled drag is cleared by `touchingContent`, so this cannot wedge.
        guard draggingID == nil else { return }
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
