import SwiftUI
import UIKit

struct LyricsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player
    @State private var showsOffsetEditor = false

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
                    // The visible band is deliberately narrow: about five to six
                    // lines of lyrics at a time. A taller band makes the current
                    // line feel lost, and the lines above and below must never be
                    // clipped by the safe area or the player chrome.
                    let visibleHeight = Self.visibleBandHeight(
                        in: geometry.size.height,
                        lineHeight: Self.lineHeight(fontSize: settings.lyricsFontSize)
                    )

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
                            // Half a band of padding on both ends. Combined with
                            // the `.center` anchor, this keeps the first and last
                            // lines reachable and fully visible instead of
                            // stopping short against the edge.
                            .padding(.vertical, visibleHeight / 2)
                        }
                        .scrollIndicators(.hidden)
                        .onChange(of: player.currentLyricIndex) { _, index in
                            guard let index,
                                  player.lyricsDocument.lines.indices.contains(index) else {
                                return
                            }
                            // Same curve and duration the line highlight uses, so
                            // the scroll and the highlight finish together.
                            withAnimation(Motion.lyricScroll) {
                                proxy.scrollTo(
                                    player.lyricsDocument.lines[index].id,
                                    anchor: .center
                                )
                            }
                        }
                        .onAppear {
                            guard let index = player.currentLyricIndex,
                                  player.lyricsDocument.lines.indices.contains(index) else {
                                return
                            }
                            proxy.scrollTo(
                                player.lyricsDocument.lines[index].id,
                                anchor: .center
                            )
                        }
                    }
                    .frame(width: geometry.size.width, height: visibleHeight)
                    // Centre the band in whatever space the player gives it, so
                    // the lyrics sit in the optical middle rather than hugging
                    // the bottom chrome.
                    .frame(
                        width: geometry.size.width,
                        height: geometry.size.height,
                        alignment: .center
                    )
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                showsOffsetEditor = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 16)
            .accessibilityLabel("调整歌词时间轴")
        }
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
    /// Height of the lyric band.
    ///
    /// Targets four lyric rows — roughly five to six lines once the
    /// translations are counted, which is what "a few lines" looks like on
    /// screen. Fewer makes the current line feel lost; more turns the panel into
    /// a wall of text. The band never exceeds the space offered, so it cannot
    /// push the player chrome off screen.
    static func visibleBandHeight(in availableHeight: CGFloat, lineHeight: CGFloat) -> CGFloat {
        let rowHeight = lineHeight
        let rowSpacing = rowHeight * 0.64
        let targetRows = 4.0
        let target = rowHeight * targetRows + rowSpacing * (targetRows - 1)
        let minimum = rowHeight * 2 + rowSpacing
        return min(max(minimum, target), max(minimum, availableHeight))
    }

    /// Height of one lyric row (original line, plus its translation when present).
    static func lineHeight(fontSize: Double) -> CGFloat {
        max(34, fontSize * 1.42)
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
            KaraokeLyricView(
                player: player,
                line: line,
                fontSize: settings.lyricsFontSize,
                weight: settings.fontWeight(settings.lyricsFontWeight),
                textColor: settings.playerTextColor,
                highlightColor: settings.playerTextColor
            )
            .frame(height: LyricsView.lineHeight(fontSize: settings.lyricsFontSize))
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
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func step(_ displayLink: CADisplayLink) {
        // The link keeps firing while paused, so without this check the view
        // burned a callback per frame doing nothing.
        guard player?.isPlaying == true else { return }
        setNeedsDisplay()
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

        var cursorX = startX
        for (index, word) in line.words.enumerated() {
            let width = wordWidths[index]
            let wordProgress = player?.lyricProgress(
                for: line,
                word: word,
                at: currentTime
            ) ?? 0
            (word.text as NSString).draw(
                at: CGPoint(x: cursorX, y: baselineY),
                withAttributes: cachedBaseAttributes
            )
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
