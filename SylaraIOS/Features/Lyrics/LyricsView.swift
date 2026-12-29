import SwiftUI
import UIKit
import MelismaKit

struct LyricsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    /// Set by the player's compact header, which owns the control that opens the
    /// offset editor. It used to float inside this view and overlapped the
    /// header's dismiss button.
    @Binding var showsOffsetEditor: Bool
    /// Tapping the lyric area goes back to the cover — the cover tap is what
    /// opened the lyrics, and tapping the lyrics returns, so the two states
    /// alternate with one gesture. `nil` (the default) keeps the old behaviour
    /// for any caller that has no cover to return to.
    var onReturnToCover: (() -> Void)? = nil

    /// MelismaKit 逐字歌词渲染面（Apple Music 风格，居中排版）。Metal 不可用
    /// 或转换失败（无可渲染行）时回退到旧的滚动列表。
    @State private var melismaDocument: MelismaKit.LyricsDocument?

    var body: some View {
        Group {
            if player.lyricsDocument.lines.isEmpty {
                if player.lyricsState == .loading {
                    loadingState
                } else {
                    emptyState
                }
            } else {
                lyricList
            }
        }
        .task(id: player.lyricsDocument) {
            // 转换是纯 CPU 的轻量活（几十到几百行）；歌词偏移已烤进文档
            // 时间戳，setLyricsOffset 换出新文档时这里会自动重转。
            melismaDocument = MelismaLyricsSurface.convert(player.lyricsDocument)
        }
        .contentShape(Rectangle())
        .onTapGesture { onReturnToCover?() }
        // The offset control lives in the player's compact header, next to the
        // dismiss button. Keeping it here as a floating overlay put it on top of
        // that button.
        .sheet(isPresented: $showsOffsetEditor) {
            offsetEditor
        }
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text("正在载入歌词…")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.secondary)
            Text("暂无歌词")
                .font(.system(size: 18, weight: .semibold))
            Text("可以为当前歌曲导入同名 LRC 文件。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            // A manual retry: the automatic fetch may have failed on a bad
            // network moment, and this re-asks both sources without waiting for
            // the song to change.
            Button {
                player.reloadLyrics()
            } label: {
                Label("重新获取", systemImage: "arrow.clockwise")
                    .font(.system(size: 14, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    /// The scrolling lyric list.
    ///
    /// Kept out of `body` as its own `some View` property: the whole list, its
    /// four `onChange` handlers and the fade mask inlined into `body` was more
    /// than the type checker could infer in one expression.
    @ViewBuilder private var lyricList: some View {
        if MelismaLyricsSurface.isSupported, let melismaDocument {
            // 点击歌词任意位置回封面（见 MelismaLyricsPlayer 注释）；不接行点击 seek。
            MelismaLyricsPlayer(
                document: melismaDocument,
                onReturnToCover: onReturnToCover
            )
        } else {
            GeometryReader { geometry in
                lyricRows(in: geometry.size)
            }
        }
    }

    private func lyricRows(in size: CGSize) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                // A plain `VStack`, not `LazyVStack`. Lazy rows only exist while
                // they are near the viewport, and `scrollTo` can only scroll to a
                // row that exists: after dragging the progress bar far away, the
                // target line had never been built, the scroll was silently
                // ignored, and the list stayed on the old lines while the audio
                // had moved on. That is exactly the "lyrics do not match after a
                // drag" symptom, and it never showed up in normal playback
                // because playback only ever crosses one line at a time.
                //
                // A lyric document is a few dozen to a couple of hundred lines, so
                // building them all is cheap and makes every jump land.
                VStack(spacing: 18) {
                    ForEach(
                        Array(player.lyricsDocument.lines.enumerated()),
                        id: \.element.id
                    ) { index, line in
                        LyricLineView(
                            line: line,
                            isCurrent: player.currentLyricIndex == index,
                            isPast: (player.currentLyricIndex ?? -1) > index,
                            showTranslation: settings.showTranslation
                        )
                        .id(line.id)
                    }
                }
                .padding(.horizontal, 20)
                // Half a screen of padding on both ends, so the first and last
                // line can scroll all the way to the centre instead of stopping
                // against the edge half-clipped.
                .padding(.vertical, size.height / 2)
            }
            .scrollIndicators(.hidden)
            // Three triggers on purpose, because the list has to follow three
            // different events and none of them covers the others:
            //
            // * playback crossing into another line changes the index and is
            //   animated;
            // * a scrub that lands inside the line already highlighted does not
            //   change the index at all, so `positionRevision` is what moves the
            //   list — instantly, since it is a jump;
            // * `isPreviewingSeek` falling back to false is the one moment that
            //   says "the seek has landed", and it is handled separately because
            //   while the finger travels the index changes on every line it
            //   crosses, and animating those made the list chase itself.
            //
            // The index handler is not gated on `isPlaying`: songs can be scrubbed
            // while paused, and a guard there was what left the list on the wrong
            // line after a drop from a paused song.
            .onChange(of: player.currentLyricIndex) { _, index in
                guard let index, !player.isPreviewingSeek else { return }
                scroll(to: index, in: proxy, animated: true)
            }
            .onChange(of: player.isPreviewingSeek) { _, previewing in
                // The drop point is only final once the player has arrived there,
                // so the list is re-centred on the line that is actually playing.
                guard !previewing else { return }
                scrollOnNextTickToPlayingLine(in: proxy, animated: false)
            }
            .onChange(of: player.positionRevision) { _, _ in
                scrollOnNextTickToPlayingLine(in: proxy, animated: false)
            }
            .onChange(of: player.lyricsDocument) { _, _ in
                // Lyrics that finished loading after playback started belong on
                // screen straight away, not after the next line boundary.
                scrollToPlayingLine(in: proxy, animated: false)
            }
            .onChange(of: player.isPlaying) { _, playing in
                // Pausing mid-scroll used to leave the list wherever the drag was;
                // resuming brought it back.
                guard playing, !player.isPreviewingSeek else { return }
                scrollToPlayingLine(in: proxy, animated: true)
            }
            .onAppear {
                scrollToPlayingLine(in: proxy, animated: false)
            }
        }
        .frame(width: size.width, height: size.height)
        // Fade the edges instead of clipping them. Hard edges cut the top and
        // bottom lines mid-glyph, which reads as a bug rather than as a design.
        //
        // The mask is only a visual fade, but a mask also governs hit testing: the
        // transparent bands at each end were refusing touches, so the first and
        // last 44pt of the lyric list could not be tapped or dragged.
        // `contentShape` restores the whole rectangle as a gesture surface.
        .mask(edgeFade)
        .contentShape(Rectangle())
    }

    private var edgeFade: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeFadeHeight)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.edgeFadeHeight)
        }
    }

    private var offsetEditor: some View {
        NavigationStack {
            Form {
                Section("当前歌曲偏移") {
                    HStack {
                        Text("时间")
                        Spacer()
                        Text(String(format: "%+.1f 秒", player.lyricsOffset))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { player.lyricsOffset },
                            set: { player.setLyricsOffset($0) }
                        ),
                        in: -5...5,
                        step: 0.1
                    )
                    HStack(spacing: 12) {
                        Button("提前 0.5 秒") {
                            player.adjustLyricsOffset(by: -0.5)
                        }
                        Spacer()
                        Button("延后 0.5 秒") {
                            player.adjustLyricsOffset(by: 0.5)
                        }
                    }
                    Button("恢复默认") {
                        player.setLyricsOffset(0)
                    }
                }
            }
            .navigationTitle("歌词时间轴")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        showsOffsetEditor = false
                    }
                }
            }
        }
    }

    /// Height of the lyric band.
    /// Height of the fade at the top and bottom of the lyric area.
    ///
    /// Tall enough to hide the glyph that is half in view, short enough that the
    /// neighbouring lines still read as context rather than as decoration.
    static let edgeFadeHeight: CGFloat = 44

    /// Centres the line `currentLyricIndex` names. Used for every event except
    /// playback crossing a line boundary.
    private func scrollToPlayingLine(in proxy: ScrollViewProxy, animated: Bool) {
        guard let index = player.currentLyricIndex,
              player.lyricsDocument.lines.indices.contains(index) else {
            return
        }
        scroll(to: index, in: proxy, animated: animated)
    }

    /// Same, deferred by one run loop turn; see `scrollOnNextTick`.
    private func scrollOnNextTickToPlayingLine(
        in proxy: ScrollViewProxy,
        animated: Bool
    ) {
        // The index is captured now, not inside the closure: by the time the
        // closure runs the player may already have moved on, and centring the
        // newer line is what left the list one step behind the highlight.
        guard let index = player.currentLyricIndex,
              player.lyricsDocument.lines.indices.contains(index) else {
            return
        }
        scrollOnNextTick(to: index, in: proxy, animated: animated)
    }

    /// Centres the given lyric line, animating only when the movement came from
    /// playback rather than from the user dragging the progress bar.
    private func scroll(to index: Int, in proxy: ScrollViewProxy, animated: Bool) {
        guard player.lyricsDocument.lines.indices.contains(index) else { return }
        let id = player.lyricsDocument.lines[index].id
        guard animated else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(id, anchor: .center)
            }
            return
        }
        withAnimation(Motion.lyricScroll) {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    /// A re-centre that runs after the current update has settled.
    ///
    /// `scrollTo` called from inside an `onChange` runs while SwiftUI is still
    /// applying that change; the scroll view may not have the new content layout
    /// yet, and the call is dropped. One run loop turn later the rows exist at
    /// their final offsets, so the jump lands.
    private func scrollOnNextTick(
        to index: Int,
        in proxy: ScrollViewProxy,
        animated: Bool
    ) {
        DispatchQueue.main.async {
            scroll(to: index, in: proxy, animated: animated)
        }
    }
}

private struct LyricLineView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    let line: LyricLine
    let isCurrent: Bool
    let isPast: Bool
    let showTranslation: Bool

    var body: some View {
        VStack(spacing: translationSpacing) {
            lyricText

            if showTranslation,
               let translation = line.translation,
               !translation.isEmpty {
                Text(translation)
                    .font(.system(
                        size: settings.translationFontSize,
                        weight: settings.fontWeight(settings.translationFontWeight)
                    ))
                    .foregroundStyle(isCurrent ? Color.primary.opacity(0.76) : Color.secondary.opacity(0.58))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
        }
        .frame(maxWidth: .infinity)
        .opacity(isCurrent ? 1 : (isPast ? 0.42 : 0.58))
        .animation(Motion.lyricScroll, value: isCurrent)
    }

    @ViewBuilder
    private var lyricText: some View {
        if isCurrent, line.isWordTimed {
            // No fixed frame: the karaoke row reports its own height through
            // `intrinsicContentSize`, which wraps the words to the same width it
            // draws into. A fixed height clipped every line that needed a second
            // row, which is most of them at the larger font sizes.
            KaraokeLyricView(
                player: player,
                line: line,
                fontSize: settings.lyricsFontSize,
                weight: settings.fontWeight(settings.lyricsFontWeight),
                textColor: settings.playerTextColor,
                highlightColor: settings.playerTextColor
            )
            .fixedSize(horizontal: false, vertical: true)
        } else {
            // A plain `Text`, not a fixed-size copy of the line, so Dynamic Type
            // and the layout system keep working: the glyphs are measured by the
            // same attributes the karaoke view draws with, so the switch between
            // the two does not change the height.
            Text(line.text)
                .font(.system(
                    size: settings.lyricsFontSize,
                    weight: settings.fontWeight(settings.lyricsFontWeight)
                ))
                .foregroundStyle(
                    isCurrent
                        ? settings.playerTextColor
                        : settings.playerTextColor.opacity(0.68)
                )
                .multilineTextAlignment(.center)
                .lineSpacing(2)
        }
    }

    private var translationSpacing: CGFloat {
        line.translation == nil ? 0 : 8
    }
}

private struct KaraokeLyricView: UIViewRepresentable {
    let player: AudioPlayerService
    let line: LyricLine
    let fontSize: Double
    let weight: Font.Weight
    let textColor: Color
    let highlightColor: Color

    func makeUIView(context: Context) -> KaraokeLyricUIView {
        let view = KaraokeLyricUIView()
        view.configure(
            player: player,
            line: line,
            fontSize: fontSize,
            weight: uiFontWeight(weight),
            textColor: UIColor(textColor),
            highlightColor: UIColor(highlightColor)
        )
        return view
    }

    func updateUIView(_ uiView: KaraokeLyricUIView, context: Context) {
        uiView.configure(
            player: player,
            line: line,
            fontSize: fontSize,
            weight: uiFontWeight(weight),
            textColor: UIColor(textColor),
            highlightColor: UIColor(highlightColor)
        )
    }

    static func dismantleUIView(_ uiView: KaraokeLyricUIView, coordinator: ()) {
        uiView.stopDisplayLink()
    }

    private func uiFontWeight(_ weight: Font.Weight) -> UIFont.Weight {
        KaraokeLyricUIView.uiFontWeight(weight)
    }
}

private final class KaraokeLyricUIView: UIView {
    private weak var player: AudioPlayerService?
    private var line: LyricLine?
    private var font = UIFont.systemFont(ofSize: 28, weight: .bold)
    private var textColor = UIColor.white
    private var highlightColor = UIColor.white
    private var wordWidths: [CGFloat] = []
    private var displayLink: CADisplayLink?
    /// Built once per configured line instead of on every frame.
    private var cachedBaseAttributes: [NSAttributedString.Key: Any] = [:]
    private var cachedHighlightAttributes: [NSAttributedString.Key: Any] = [:]
    /// The dimmed layer, drawn once per configured line and blitted afterwards.
    private var cachedBaseImage: UIImage?
    /// The geometry `cachedBaseImage` was drawn for.
    private var cachedBaseImageWidth: CGFloat = 0
    private var cachedBaseImageHeight: CGFloat = 0
    /// Number of rows the cached image was rendered with.
    private var cachedBaseImageRows = 0
    /// Words grouped into rows for `cachedRowsWidth`, and the width they were
    /// measured against.
    private var cachedRows: [[Int]] = []
    private var cachedRowsWidth: CGFloat = -1
    /// Width the intrinsic height was last measured at, so a row only re-measures
    /// when its width actually changes.
    private var cachedIntrinsicWidth: CGFloat = -1
    /// Gap between wrapped rows. Matches the plain `Text`'s `lineSpacing`, so the
    /// row does not jump when it becomes the highlighted one.
    private static let lineSpacing: CGFloat = 2

    static func uiFontWeight(_ weight: Font.Weight) -> UIFont.Weight {
        switch weight {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .bold
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
    }

    func configure(
        player: AudioPlayerService,
        line: LyricLine,
        fontSize: Double,
        weight: UIFont.Weight,
        textColor: UIColor,
        highlightColor: UIColor
    ) {
        self.player = player
        self.line = line
        self.font = UIFont.systemFont(ofSize: fontSize, weight: weight)
        self.textColor = textColor
        self.highlightColor = highlightColor
        wordWidths = line.words.map {
            ($0.text as NSString).size(withAttributes: [.font: self.font]).width
        }
        cachedBaseAttributes = [
            .font: font,
            .foregroundColor: textColor.withAlphaComponent(0.34)
        ]
        cachedHighlightAttributes = [
            .font: font,
            .foregroundColor: highlightColor
        ]
        cachedBaseImage = nil
        cachedBaseImageRows = 0
        cachedRows = []
        cachedRowsWidth = -1
        invalidateIntrinsicContentSize()
        // Only drive the animation while there is something to animate.
        player.isPlaying ? startDisplayLink() : stopDisplayLink()
        setNeedsDisplay()
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        // `.common` runs the link during scroll and other tracking, which is
        // what keeps the highlight in step with the audio instead of lagging a
        // frame behind while the user interacts.
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func step(_ displayLink: CADisplayLink) {
        // The link keeps firing while paused, so without this check the view
        // burned a callback per frame doing nothing.
        guard player?.isPlaying == true else { return }
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        let widthChanged = abs(cachedIntrinsicWidth - bounds.width) > 0.5
        super.layoutSubviews()
        // Re-rendered lazily on the next `draw(_:)` rather than here: the row gets
        // its size after the first draw, and a cache pinned to that empty size
        // would have clipped the whole line.
        cachedBaseImage = nil
        if widthChanged {
            cachedRows = []
            cachedRowsWidth = -1
            cachedIntrinsicWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    /// The height the row needs at its current width, from the real glyphs.
    ///
    /// Uses the same greedy wrap as `draw(_:)`, so a wrapped line reserves exactly
    /// the room it draws into instead of being clipped to one row.
    override var intrinsicContentSize: CGSize {
        let rows = rowsFittingWidth()
        let count = max(1, rows.count)
        let height = CGFloat(count) * font.lineHeight
            + CGFloat(count - 1) * Self.lineSpacing
        return CGSize(width: UIView.noIntrinsicMetric, height: max(1, height))
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let line,
              !line.words.isEmpty else {
            return
        }
        let rows = rowsFittingWidth()
        guard !rows.isEmpty else { return }

        let currentTime = player?.preciseCurrentTime() ?? 0
        let rowHeight = font.lineHeight + Self.lineSpacing
        let textHeight = CGFloat(rows.count) * font.lineHeight
            + CGFloat(max(0, rows.count - 1)) * Self.lineSpacing
        let firstRowTop = max(0, (bounds.height - textHeight) / 2)

        // The dimmed text only changes when the row is resized or the line
        // changes, so it is rendered once and blitted afterwards. There is no
        // horizontal scrolling any more, so the image no longer depends on the
        // line's progress.
        if cachedBaseImage == nil
            || cachedBaseImageWidth != bounds.width
            || cachedBaseImageHeight != bounds.height
            || cachedBaseImageRows != rows.count {
            cachedBaseImage = renderBaseLayer(
                rows: rows,
                firstRowTop: firstRowTop,
                rowHeight: rowHeight
            )
            cachedBaseImageWidth = bounds.width
            cachedBaseImageHeight = bounds.height
            cachedBaseImageRows = rows.count
        }
        if let cachedBaseImage {
            cachedBaseImage.draw(in: bounds)
        }

        for (rowIndex, row) in rows.enumerated() {
            let rowWidth = row.reduce(CGFloat.zero) { $0 + wordWidths[$1] }
            var cursorX = (bounds.width - rowWidth) / 2
            let rowTop = firstRowTop + CGFloat(rowIndex) * rowHeight
            for wordIndex in row {
                let word = line.words[wordIndex]
                let width = wordWidths[wordIndex]
                let wordProgress = player?.lyricProgress(
                    for: line,
                    word: word,
                    at: currentTime
                ) ?? 0
                if wordProgress > 0 {
                    context.saveGState()
                    context.clip(
                        to: CGRect(
                            x: cursorX,
                            y: rowTop,
                            width: width * CGFloat(wordProgress),
                            height: font.lineHeight
                        )
                    )
                    (word.text as NSString).draw(
                        at: CGPoint(x: cursorX, y: rowTop),
                        withAttributes: cachedHighlightAttributes
                    )
                    context.restoreGState()
                }
                cursorX += width
            }
        }
    }

    /// Splits the words into rows that fit the current width, greedily, and
    /// centres every row.
    ///
    /// Previously a line wider than the row was treated as one overflowing row and
    /// slid horizontally with the song, so a long lyric started hard against the
    /// left edge and crawled right — read as "long lines are left-aligned". There
    /// is no scrolling now: the line wraps into as many rows as it needs, and each
    /// row is centred on its own.
    private func rowsFittingWidth() -> [[Int]] {
        guard let line, !line.words.isEmpty else { return [] }
        let width = bounds.width > 1
            ? bounds.width
            : max(1, UIScreen.main.bounds.width - 40)
        if cachedRowsWidth == width, !cachedRows.isEmpty {
            return cachedRows
        }

        var rows: [[Int]] = []
        var current: [Int] = []
        var cursor: CGFloat = 0
        for wordIndex in line.words.indices {
            let wordWidth = wordWidths[wordIndex]
            // Keep at least one word per row even if a single word is wider than
            // the row, otherwise the loop would emit empty rows.
            if !current.isEmpty, cursor + wordWidth > width {
                rows.append(current)
                current = []
                cursor = 0
            }
            current.append(wordIndex)
            cursor += wordWidth
        }
        if !current.isEmpty { rows.append(current) }
        cachedRowsWidth = width
        cachedRows = rows
        invalidateIntrinsicContentSize()
        return rows
    }

    /// Draws the dimmed text once into an image that later frames can blit.
    private func renderBaseLayer(
        rows: [[Int]],
        firstRowTop: CGFloat,
        rowHeight: CGFloat
    ) -> UIImage? {
        guard let line else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        return renderer.image { _ in
            for (rowIndex, row) in rows.enumerated() {
                let rowWidth = row.reduce(CGFloat.zero) { $0 + wordWidths[$1] }
                var cursorX = (bounds.width - rowWidth) / 2
                let rowTop = firstRowTop + CGFloat(rowIndex) * rowHeight
                for wordIndex in row {
                    (line.words[wordIndex].text as NSString).draw(
                        at: CGPoint(x: cursorX, y: rowTop),
                        withAttributes: cachedBaseAttributes
                    )
                    cursorX += wordWidths[wordIndex]
                }
            }
        }
    }
}

extension AppSettings {
    func fontWeight(_ value: Int) -> Font.Weight {
        switch value {
        case ..<350: return .light
        case ..<450: return .regular
        case ..<550: return .medium
        case ..<700: return .semibold
        case ..<850: return .bold
        default: return .heavy
        }
    }
}
