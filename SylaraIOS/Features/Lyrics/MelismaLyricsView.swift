import SwiftUI
import Metal
import MelismaKit

/// Sylara 歌词模型 → MelismaKit 文档转换 + Apple Music 式逐字歌词渲染面。
///
/// 对齐说明：上游 MelismaKit 非对唱行默认左对齐，本项目使用本地化补丁
/// （Vendor/MelismaKit）把每行与间奏三点改为水平居中，并在宿主配置里把
/// 焦点行放到视口纵向正中；保留原逐字扫亮、景深模糊与弹簧动效。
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
/// 本地化的 MelismaKit 在 `LyricsView.handleTap` 里先触发 `.onSurfaceTap`
/// 并直接返回，因此既不会跳播放位置，也不会把视图弹回当前播放句。
/// 长按手势与内置 Copy 上下文菜单已在本地库中移除。
struct MelismaLyricsPlayer: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(AppSettings.self) private var settings

    let document: MelismaKit.LyricsDocument
    var onReturnToCover: (() -> Void)? = nil

    /// 焦点行纵向居中；关闭按压/悬停高亮方框。
    private var configuration: MelismaKit.LyricsConfiguration {
        var config = MelismaKit.LyricsConfiguration()
        config.layout.focusAnchor = .center
        config.layout.focusPosition = 0.5
        config.layout.focusOffset = 0
        // 接上设置里的歌词字号/字重：MelismaKit 默认 fontSize=nil 会按视口
        // 宽度自适应，设置项被完全忽略（用户调了没反应的原因）。
        // translationSize 派生 0.55×，翻译行随主行一起缩放。
        config.typography.fontSize = settings.lyricsFontSize
        config.typography.fontWeight = .css(Double(settings.lyricsFontWeight))
        // 收紧入场/切行弹簧：默认 springBounce=0.6 在切到歌词面板时过冲明显，
        // 保留逐字扫亮与景深模糊，只把位置弹簧压到接近临界阻尼。
        config.motion.springDuration = 0.40
        config.motion.springBounce = 0.12
        config.motion.dynamicSpringDuration = false
        config.behavior.interaction.showsTapHighlight = false
        config.behavior.interaction.showsHoverBackground = false

        // 高亮稳健性：默认 dark 调色板只靠同一白色的 0.36 → 1.0 透明度差区分
        // 「已唱 / 未唱」，且 LyricsPlayer 默认对整个视图套 SwiftUI
        // .blendMode(.plusLighter)。iOS 真机双图层 Plus Lighter 合成行为在
        // 不同系统/设备上可能不一致，系统「增强对比度」也会把低透明度字提亮，
        // 结果就是某个设备上看不出扫亮。这里改成：
        // 1) 关闭 SwiftUI plusLighter，走普通 alpha 合成（深色面板上观感一致）；
        // 2) 锁死深色墨色，不随 traitCollection 判定浮动；
        // 3) 已唱暖白 / 未唱冷灰白，颜色与透明度双重区分。
        config.appearance.compositing.surfaceBlendMode = .normal
        var palette = MelismaKit.LyricsPalette.dark
        palette.mainActive = MelismaKit.LyricsColor(1, 0.98, 0.92, alpha: 1)
        palette.mainInactive = MelismaKit.LyricsColor(0.78, 0.80, 0.86, alpha: 0.32)
        config.appearance.palette = palette
        return config
    }

    var body: some View {
        LyricsPlayer(
            document: document,
            time: player.currentTime,
            isPlaying: player.isPlaying,
            configuration: configuration
        )
        .onSurfaceTap { onReturnToCover?() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
