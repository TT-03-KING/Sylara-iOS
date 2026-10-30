import SwiftUI
import UIKit

struct LyricsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    /// Set by the player's compact header, which owns the control that opens the
    /// offset editor. It used to float inside this view and overlapped the
    /// header's dismiss button.
    @Binding var showsOffsetEditor: Bool

    var body: some View {
        Group {
            if player.lyricsDocument.lines.isEmpty {
                if player.lyricsState == .loading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在载入歌词…")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(32)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 34, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("暂无歌词")
                            .font(.system(size: 18, weight: .semibold))
                        Text("可以为当前歌曲导入同名 LRC 文件。")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(32)
                }
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            LazyVStack(spacing: 18) {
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
                            // Half a screen of padding on both ends, so the first
                            // and last line can scroll all the way to the centre
                            // instead of stopping against the edge half-clipped.
                            .padding(.vertical, geometry.size.height / 2)
                        }
                        .scrollIndicators(.hidden)
                        // Two triggers on purpose, because the list has to follow
                        // two different events and they do not both show up as a
                        // change of `currentLyricIndex`:
                        //
                        // * playback crossing into another line changes the index
                        //   and is animated;
                        // * a seek can land inside a long instrumental or a held
                        //   line, so the index does not change at all — only
                        //   `positionRevision` does. That jump has to be instant,
                        //   and it is also what re-centres the list when the user
                        //   drops the progress bar without leaving the line.
                        //
                        // Scrolling from `isPreviewingSeek` alone cannot cover
                        // either case: it is already `true` while the finger
                        // travels, so preview → commit is not a state change.
                        .onChange(of: player.currentLyricIndex) { _, index in
                            guard let index, player.isPlaying else { return }
                            scroll(to: index, in: proxy, animated: true)
                        }
                        .onChange(of: player.positionRevision) { _, _ in
                            scrollToPlayingLine(in: proxy, animated: false)
                        }
                        .onChange(of: player.lyricsDocument) { _, _ in
                            // Lyrics that finished loading after playback started
                            // belong on screen straight away, not after the next
                            // line boundary.
                            scrollToPlayingLine(in: proxy, animated: false)
                        }
                        .onChange(of: player.isPlaying) { _, playing in
                            // Pausing mid-scroll used to leave the list wherever
                            // the drag was; resuming brought it back.
                            guard playing else { return }
                            scrollToPlayingLine(in: proxy, animated: true)
                        }
                        .onAppear {
                            scrollToPlayingLine(in: proxy, animated: false)
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    // Fade the edges instead of clipping them. Hard edges cut the
                    // top and bottom lines mid-glyph, which reads as a bug rather
                    // than as a design.
                    //
                    // The mask is only a visual fade, but a mask also governs hit
                    // testing: the transparent bands at each end were refusing
                    // touches, so the first and last 44pt of the lyric list could
                    // not be tapped or dragged. `contentShape` restores the whole
                    // rectangle as a gesture surface.
                    .mask(
                        VStack(spacing: 0) {
                            LinearGradient(
                                colors: [.clear, .black],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: Self.edgeFadeHeight)
                            Color.black
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: Self.edgeFadeHeight)
                        }
                    )
                    .contentShape(Rectangle())
                }
            }
        }
        // The offset control lives in the player's compact header, next to the
        // dismiss button. Keeping it here as a floating overlay put it on top of
        // that button.
        .sheet(isPresented: $showsOffsetEditor) {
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
}

private struct LyricLineView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    let line: LyricLine
    let isCurrent: Bool
    let isPast: Bool
    let showTranslation: Bool

    /// Height reserved for the karaoke canvas, which draws its own text and
    /// therefore cannot report an intrinsic size.
    static func karaokeLineHeight(fontSize: Double) -> CGFloat {
        max(34, fontSize * 1.42)
    }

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
            KaraokeLyricView(
                player: player,
                line: line,
                fontSize: settings.lyricsFontSize,
                weight: settings.fontWeight(settings.lyricsFontWeight),
                textColor: settings.playerTextColor,
                highlightColor: settings.playerTextColor
            )
            .frame(height: Self.karaokeLineHeight(fontSize: settings.lyricsFontSize))
        } else {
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
    private var cachedTotalWidth: CGFloat = 0
    /// The dimmed layer, drawn once per configured line and blitted afterwards.
    private var cachedBaseImage: UIImage?
    /// The geometry `cachedBaseImage` was drawn for. While a line overflows its
    /// row, the layer is shifted by the line's progress so the highlight stays
    /// on the visible part; that shift has to be pre-rendered too, not applied to
    /// the blit, or the dimmed text stays behind while the highlight scrolls.
    private var cachedBaseImageWidth: CGFloat = 0
    private var cachedBaseImageHeight: CGFloat = 0
    private var cachedBaseImageStartX: CGFloat = .nan
    private var cachedBaseImageBaselineY: CGFloat = .nan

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
        cachedTotalWidth = wordWidths.reduce(0, +)
        cachedBaseImage = nil
        cachedBaseImageStartX = .nan
        cachedBaseImageBaselineY = .nan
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
        super.layoutSubviews()
        // Re-rendered lazily on the next `draw(_:)` rather than here: the row gets
        // its size after the first draw, and a cache pinned to that empty size
        // would have clipped the whole line.
        cachedBaseImage = nil
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let line,
              !line.words.isEmpty else {
            return
        }

        let currentTime = player?.preciseCurrentTime() ?? 0
        let lineProgress: CGFloat = {
            guard line.duration > 0 else { return 0 }
            return CGFloat(min(1, max(0, (currentTime - line.startTime) / line.duration)))
        }()
        let overflow = max(0, cachedTotalWidth - bounds.width)
        let startX = overflow > 0
            ? -overflow * lineProgress
            : (bounds.width - cachedTotalWidth) / 2
        let baselineY = (bounds.height - font.lineHeight) / 2

        // The dimmed text only changes when the row is resized or when the
        // overflow scroll puts it at a new offset, so the image is reused as long
        // as those two things hold. The offset is bucketed to whole points to keep
        // an overflowing line from re-rendering on every single frame.
        let renderedStartX = overflow > 0 ? (startX * scale).rounded(.down) / scale : startX
        if cachedBaseImage == nil
            || cachedBaseImageWidth != bounds.width
            || cachedBaseImageHeight != bounds.height
            || cachedBaseImageStartX != renderedStartX
            || cachedBaseImageBaselineY != baselineY {
            cachedBaseImage = renderBaseLayer(startX: renderedStartX, baselineY: baselineY)
            cachedBaseImageWidth = bounds.width
            cachedBaseImageHeight = bounds.height
            cachedBaseImageStartX = renderedStartX
            cachedBaseImageBaselineY = baselineY
        }
        if let cachedBaseImage {
            cachedBaseImage.draw(in: bounds)
        }

        var cursorX = startX
        for (index, word) in line.words.enumerated() {
            let width = wordWidths[index]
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
                        y: baselineY,
                        width: width * CGFloat(wordProgress),
                        height: font.lineHeight
                    )
                )
                (word.text as NSString).draw(
                    at: CGPoint(x: cursorX, y: baselineY),
                    withAttributes: cachedHighlightAttributes
                )
                context.restoreGState()
            }
            cursorX += width
        }
    }

    /// Draws the dimmed text once into an image that later frames can blit.
    private func renderBaseLayer(startX: CGFloat, baselineY: CGFloat) -> UIImage? {
        guard let line else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        return renderer.image { _ in
            var cursorX = startX
            for (index, word) in line.words.enumerated() {
                (word.text as NSString).draw(
                    at: CGPoint(x: cursorX, y: baselineY),
                    withAttributes: cachedBaseAttributes
                )
                cursorX += wordWidths[index]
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
