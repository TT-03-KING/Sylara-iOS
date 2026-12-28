import SwiftUI
import Metal
import MelismaKit

/// Sylara 歌词模型 → MelismaKit 文档转换 + Apple Music 式逐字歌词渲染面。
///
/// 对齐说明：MelismaKit 是 Apple Music 风格组件，行文本默认**居中**排版
/// （对唱第二声部右分列），无需额外配置。
enum MelismaLyricsSurface {
    /// Metal 不可用（理论上仅模拟器/无 GPU 环境）时整体回退到旧歌词列表。
    static let isSupported: Bool = MTLCreateSystemDefaultDevice() != nil

    /// Sylara 的 `LyricsDocument`（LRC/TTML/QRC/YRC 解析结果，秒制时间戳）
    /// → MelismaKit 的 `LyricsDocument`。无可渲染行时返回 `nil`。
    ///
    /// 逐字行直接映射 `LyricWord`；纯行级歌词用 `LyricLine(range:text:)`
    /// 便捷构造器（MelismaKit 内部做离散高亮）。和声/背景人声（网易云
    /// YRC 的 `isBackground` 词）拆到 `LyricGroup.background` 单独渲染。
    /// 歌词偏移不在这里处理——`setLyricsOffset` 已把偏移烤进文档时间戳。
    static func convert(_ document: LyricsDocument) -> MelismaKit.LyricsDocument? {
        var groups: [MelismaKit.LyricGroup] = []
        for line in document.lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = max(0, line.startTime)
            // 结束早于开始（脏数据）时按开放区间处理；行区间闭合才参与
            // Melisma 的可靠尾奏判定。
            let end: Double? = line.endTime > line.startTime
                ? max(0, line.endTime)
                : nil
            let range = MelismaKit.LyricRange(start, end)

            // 必须是 var：翻译层在下面 append 进 main.translations，
            // let 结构体不允许修改属性。
            var main: MelismaKit.LyricLine
            var background: MelismaKit.LyricLine?

            if line.isWordTimed {
                let timedWords = melismaWords(line.words.filter { $0.isBackground != true })
                let backgroundWords = melismaWords(line.words.filter { $0.isBackground == true })
                if timedWords.count >= 2 {
                    main = MelismaKit.LyricLine(
                        range: range,
                        words: timedWords,
                        isWordTimed: true
                    )
                    if !backgroundWords.isEmpty {
                        background = MelismaKit.LyricLine(
                            range: range,
                            words: backgroundWords,
                            isWordTimed: true,
                            isBackground: true
                        )
                    }
                } else {
                    // 逐字数据退化（只有 1 个词或时间无效）：按整行处理。
                    main = MelismaKit.LyricLine(range: range, text: text)
                }
            } else {
                main = MelismaKit.LyricLine(range: range, text: text)
            }

            if let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translation.isEmpty {
                main.translations.append(
                    MelismaKit.LyricTextLayer(language: "zh-Hans", text: translation)
                )
            }
            if let background {
                groups.append(MelismaKit.LyricGroup(main: main, background: background))
            } else {
                groups.append(MelismaKit.LyricGroup(main: main))
            }
        }
        guard !groups.isEmpty else { return nil }
        return MelismaKit.LyricsDocument(groups: groups)
    }

    /// Sylara 的 `LyricWord`（起点/终点秒制）→ Melisma 的 `LyricWord`。
    /// 词文本原样保留（空格参与排版）；起止非法的词按开放区间处理。
    private static func melismaWords(_ words: [LyricWord]) -> [MelismaKit.LyricWord] {
        words.compactMap { word in
            guard !word.text.isEmpty else { return nil }
            let start = max(0, word.startTime)
            let end: Double? = word.endTime > word.startTime
                ? max(0, word.endTime)
                : nil
            return MelismaKit.LyricWord(text: word.text, range: MelismaKit.LyricRange(start, end))
        }
    }
}

/// 播放页歌词面板的 MelismaKit 渲染面。
///
/// 用声明式入口 `LyricsPlayer(document:time:isPlaying:)`：文档身份走 O(1)
/// 快路径，时间由播放器的周期观察器（5Hz）驱动，组件内部按 1x 外推；
/// Sylara 无倍速功能，固定 rate 足够。
///
/// **刻意不接 `.onLineTap` seek**：Sylara 的手势契约是「点歌词任意位置 =
/// 关闭面板回封面」（点封面开歌词、点歌词返回，一个手势切换两种状态）。
/// Melisma 的行点击是跳转播放位置，且其内部 UIKit/Metal 手势优先级高于
/// 父级 SwiftUI 手势——接了它，「点歌词回封面」就被吃掉了。保持点击回
/// 封面不变；若以后要行级跳转，用 `.onLongPress`（不与点击冲突）另行评估。
struct MelismaLyricsPlayer: View {
    @Environment(AudioPlayerService.self) private var player

    let document: MelismaKit.LyricsDocument

    var body: some View {
        LyricsPlayer(
            document: document,
            time: player.currentTime,
            isPlaying: player.isPlaying
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
