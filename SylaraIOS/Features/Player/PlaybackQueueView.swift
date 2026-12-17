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

    /// Rows are one fixed height, which is what makes the drag arithmetic and
    /// the gap-opening exact — no measuring, no per-row offsets to reconcile.
    private static let rowHeight: CGFloat = 56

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
        // There is deliberately **no gesture attached to the scroll view or to
        // its rows**. Any SwiftUI gesture inside a `ScrollView` competes with
        // the scroll view's pan, and three attempts with long-press/sequenced
        // gestures all ended with a list that would not scroll. The long press
        // that starts a reorder is a UIKit recogniser placed over the rows
        // (see `QueueReorderGesture`): a press recogniser leaves the pan alone
        // and is cancelled by it when the finger moves, which is exactly the
        // behaviour wanted.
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
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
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
                        row(entries[index], index: index)
                    }
                }
                .overlay {
                    QueueReorderGesture(
                        rowCount: entries.count,
                        rowHeight: Self.rowHeight,
                        onBegin: { beginDrag(at: $0, entries: entries) },
                        onMove: { moveDrag(translation: $0) },
                        onEnd: { endDrag() },
                        onTap: { index in
                            guard entries.indices.contains(index), draggingID == nil else { return }
                            player.playQueueIndex(entries[index].index)
                        }
                    )
                }
            }
        }
    }

    /// A row in "接下来". It renders only songs still to come — the current
    /// song has its own header above.
    private func row(_ entry: QueueEntry, index: Int) -> some View {
        let isDragging = draggingID == entry.id
        return HStack(spacing: LayoutMetrics.songRowSpacing) {
            // 44pt 的行不需要 420px 的封面：`ArtworkView` 默认 maxSide=420，
            // 队列一开就把每首歌都按大图解码一次，这是面板迟钝的主因。
            // 220 是缓存里已有的档位，和迷你播放条共用，命中即可同步出图。
            ArtworkView(song: entry.song, cornerRadius: 9, maxSide: 220)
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
                .fill(isDragging ? Color.primary.opacity(0.14) : Color.clear)
        }
        // The lift: a hair larger than the slot and floating above the list.
        // Animated by the transaction that `beginDrag` opens; the commit on
        // release resets it without animation, so nothing slides afterwards.
        .scaleEffect(isDragging ? 1.02 : 1)
        .shadow(
            color: isDragging ? Color.black.opacity(0.28) : Color.clear,
            radius: isDragging ? 14 : 0,
            y: isDragging ? 6 : 0
        )
        .offset(y: verticalOffset(index: index, id: entry.id))
        .zIndex(isDragging ? 1 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.song.title)，\(entry.song.displayArtist)")
        .accessibilityHint("轻点播放这首歌")
    }

    private func beginDrag(at index: Int, entries: [QueueEntry]) {
        guard entries.indices.contains(index), draggingID == nil else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
            draggingID = entries[index].id
            dragOrigin = index
            dragTarget = index
            dragTranslation = 0
        }
        // The one piece of feedback that says "this row is now held, you can
        // move it" — without it the lift is easy to miss on a dark panel.
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func moveDrag(translation: CGFloat) {
        guard let origin = dragOrigin else { return }
        let count = upcoming.count
        guard count > 0 else { return }
        dragTranslation = translation
        let steps = Int((translation / Self.rowHeight).rounded())
        let target = min(max(origin + steps, 0), count - 1)
        guard target != dragTarget else { return }
        // Only the neighbours' shift is animated. The dragged row follows the
        // finger frame by frame (its offset is set outside this transaction),
        // and the commit on release runs with no animation at all.
        withAnimation(.interactiveSpring(response: 0.26, dampingFraction: 0.9, blendDuration: 0.15)) {
            dragTarget = target
        }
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
            // 点击循环，与循环模式同一个交互：顺序 → 随机 → 心动 → 顺序。
            Button {
                player.cyclePlaybackMode()
            } label: {
                controlLabel(
                    icon: player.playbackMode.icon,
                    title: playbackModeTitle,
                    highlighted: player.playbackMode != .sequential
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.playbackMode.title)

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
        case .heartFeel: return "心动"
        }
    }

    private var repeatModeTitle: String {
        switch player.repeatMode {
        case .off: return "不循环"
        case .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }

    private func controlLabel(icon: String, title: String, highlighted: Bool) -> some View {
        HStack(spacing: Sp.xs + 2) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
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

/// The long press that lifts a queue row, as a UIKit recogniser.
///
/// A SwiftUI long-press gesture in this position makes the whole list stop
/// scrolling: it sits in the same gesture arena as the scroll view's pan and
/// wins it. `UILongPressGestureRecognizer` loses to the pan as soon as the
/// finger moves, so a normal swipe still scrolls — and once it does begin, the
/// scroll view is switched off for the duration of the drag so the row can be
/// positioned under the finger.
private struct QueueReorderGesture: UIViewRepresentable {
    let rowCount: Int
    let rowHeight: CGFloat
    let onBegin: (Int) -> Void
    let onMove: (CGFloat) -> Void
    let onEnd: () -> Void
    let onTap: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        let press = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.pressed(_:))
        )
        press.minimumPressDuration = 0.3
        // More than the system's 10 pt: the row is small and the finger often
        // settles a little while holding. A real swipe moves further than this
        // and cancels the press, which is what keeps scrolling working.
        press.allowableMovement = 18
        // The rows underneath still need their taps, and the scroll view's pan
        // must keep observing this touch.
        press.cancelsTouchesInView = false
        press.delegate = context.coordinator
        view.addGestureRecognizer(press)
        context.coordinator.press = press

        // 轻点也要放在同一层覆盖视图上：SwiftUI 的 onTapGesture 位于这层
        // 透明视图下面，会被它吃掉。tap 在 long-press 生效前结束，互不冲突。
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.tapped(_:))
        )
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: QueueReorderGesture
        weak var press: UILongPressGestureRecognizer?
        private var startY: CGFloat = 0
        private var isActive = false

        init(_ parent: QueueReorderGesture) {
            self.parent = parent
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard isActive == false,
                  parent.rowCount > 0,
                  gesture.state == .ended else { return }
            let index = min(max(Int(gesture.location(in: gesture.view).y / parent.rowHeight), 0), parent.rowCount - 1)
            parent.onTap(index)
        }

        @objc func pressed(_ gesture: UILongPressGestureRecognizer) {
            let location = gesture.location(in: gesture.view)
            switch gesture.state {
            case .began:
                guard parent.rowCount > 0 else { return }
                let index = min(max(Int(location.y / parent.rowHeight), 0), parent.rowCount - 1)
                startY = location.y
                isActive = true
                enclosingScrollView(gesture.view)?.isScrollEnabled = false
                parent.onBegin(index)
            case .changed:
                guard isActive else { return }
                parent.onMove(location.y - startY)
            case .ended, .cancelled, .failed:
                guard isActive else { return }
                isActive = false
                enclosingScrollView(gesture.view)?.isScrollEnabled = true
                parent.onEnd()
            default:
                break
            }
        }

        /// Let the press run alongside the scroll view's pan; the pan wins the
        /// moment the finger travels, which is the behaviour a list needs.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private func enclosingScrollView(_ view: UIView?) -> UIScrollView? {
            var current = view?.superview
            while let candidate = current {
                if let scroll = candidate as? UIScrollView { return scroll }
                current = candidate.superview
            }
            return nil
        }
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
