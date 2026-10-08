import SwiftUI

struct LyricsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        Group {
            if player.lyricsDocument.lines.isEmpty {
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
            } else {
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
                        .padding(.vertical, 80)
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: player.currentLyricIndex) { _, index in
                        guard let index,
                              player.lyricsDocument.lines.indices.contains(index) else {
                            return
                        }
                        withAnimation(.easeInOut(duration: 0.34)) {
                            proxy.scrollTo(player.lyricsDocument.lines[index].id, anchor: .center)
                        }
                    }
                    .onAppear {
                        guard let index = player.currentLyricIndex,
                              player.lyricsDocument.lines.indices.contains(index) else {
                            return
                        }
                        proxy.scrollTo(player.lyricsDocument.lines[index].id, anchor: .center)
                    }
                }
            }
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
        .animation(.easeOut(duration: 0.18), value: isCurrent)
    }

    @ViewBuilder
    private var lyricText: some View {
        if isCurrent, line.isWordTimed {
            ScrollingLyricLine(
                text: highlightedWords,
                progress: lineProgress,
                fontSize: settings.lyricsFontSize,
                weight: settings.fontWeight(settings.lyricsFontWeight)
            )
        } else {
            Text(line.text)
                .font(.system(
                    size: settings.lyricsFontSize,
                    weight: settings.fontWeight(settings.lyricsFontWeight)
                ))
                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary.opacity(0.78))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
        }
    }

    private var highlightedWords: Text {
        line.words.reduce(Text("")) { partial, word in
            let progress = player.lyricProgress(for: line, word: word)
            let color: Color
            if progress >= 1 {
                color = .accentColor
            } else if progress > 0 {
                color = .accentColor.opacity(0.48 + progress * 0.52)
            } else {
                color = .primary.opacity(0.38)
            }
            return partial + Text(word.text).foregroundColor(color)
        }
    }

    private var lineProgress: Double {
        guard line.duration > 0 else { return 0 }
        return min(1, max(0, (player.currentTime - line.startTime) / line.duration))
    }

    private var translationSpacing: CGFloat {
        line.translation == nil ? 0 : 8
    }
}

private struct ScrollingLyricLine: View {
    let text: Text
    let progress: Double
    let fontSize: Double
    let weight: Font.Weight
    @State private var textWidth: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let overflow = max(0, textWidth - geometry.size.width)
            text
                .font(.system(size: fontSize, weight: weight))
                .fixedSize(horizontal: true, vertical: false)
                .background {
                    GeometryReader { textGeometry in
                        Color.clear.preference(
                            key: LyricTextWidthKey.self,
                            value: textGeometry.size.width
                        )
                    }
                }
                .offset(x: -overflow * progress)
                .frame(width: geometry.size.width, alignment: .leading)
        }
        .frame(height: max(34, fontSize * 1.35))
        .clipped()
        .onPreferenceChange(LyricTextWidthKey.self) { width in
            textWidth = width
        }
    }
}

private struct LyricTextWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
