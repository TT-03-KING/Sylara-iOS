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
    /// 亮封面用深色墨（true），暗封面用浅色墨（false）；随当前歌曲封面亮度自适应。
    @State private var prefersDarkInk = false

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

        // 高亮稳健性：关闭 plusLighter，走普通 alpha 合成；墨色按封面平均亮度
        // 在深墨/浅墨两套高对比调色板间切换，并抬高未唱/翻译行的 alpha 下限，
        // 避免亮封面把白字吃掉、暗封面把未唱灰字吃掉（与背景融为一体）。
        config.appearance.compositing.surfaceBlendMode = .normal
        // 默认 contentOpacity=0.8 会把所有行（含正在唱的高亮行）整体再压暗 20%。
        config.appearance.contentOpacity = 1.0
        config.appearance.inactiveRowOpacity = 0.95
        var palette = prefersDarkInk
            ? MelismaKit.LyricsPalette.light
            : MelismaKit.LyricsPalette.dark
        if prefersDarkInk {
            // 亮封面：深墨 + 高 alpha，已唱/未唱靠明度与暖冷双重区分。
            palette.mainActive = MelismaKit.LyricsColor(0.05, 0.06, 0.08, alpha: 1)
            palette.mainInactive = MelismaKit.LyricsColor(0.10, 0.11, 0.14, alpha: 0.68)
            palette.lineTimingInactive = MelismaKit.LyricsColor(0.10, 0.11, 0.14, alpha: 0.70)
            palette.secondary = MelismaKit.LyricsColor(0.14, 0.15, 0.18, alpha: 0.64)
            palette.lineTimingSecondary = palette.secondary
            palette.backgroundActive = MelismaKit.LyricsColor(0.08, 0.09, 0.11, alpha: 0.80)
            palette.backgroundInactive = MelismaKit.LyricsColor(0.14, 0.15, 0.18, alpha: 0.50)
            palette.backgroundKaraoke = MelismaKit.LyricsColor(0.06, 0.07, 0.09, alpha: 0.86)
            palette.footer = MelismaKit.LyricsColor(0.14, 0.15, 0.18, alpha: 0.60)
        } else {
            // 暗封面：暖白高亮 / 冷白未唱（alpha 从 0.32 提到 0.70）。
            palette.mainActive = MelismaKit.LyricsColor(1, 0.98, 0.92, alpha: 1)
            palette.mainInactive = MelismaKit.LyricsColor(0.88, 0.90, 0.95, alpha: 0.70)
            palette.lineTimingInactive = MelismaKit.LyricsColor(0.88, 0.90, 0.95, alpha: 0.72)
            palette.secondary = MelismaKit.LyricsColor(0.84, 0.87, 0.93, alpha: 0.66)
            palette.lineTimingSecondary = palette.secondary
            palette.backgroundActive = MelismaKit.LyricsColor(0.95, 0.95, 0.97, alpha: 0.82)
            palette.backgroundInactive = MelismaKit.LyricsColor(0.82, 0.84, 0.90, alpha: 0.55)
            palette.backgroundKaraoke = MelismaKit.LyricsColor(0.95, 0.95, 0.97, alpha: 0.86)
            palette.footer = MelismaKit.LyricsColor(0.82, 0.84, 0.90, alpha: 0.60)
        }
        config.appearance.palette = palette
        return config
    }

    var body: some View {
        ZStack {
            // 轻量遮罩平滑封面局部明暗波动，保证文字不与背景融为一体。
            (prefersDarkInk ? Color.white.opacity(0.10) : Color.black.opacity(0.22))
                .ignoresSafeArea()
                .allowsHitTesting(false)
            LyricsPlayer(
                document: document,
                time: player.currentTime,
                isPlaying: player.isPlaying,
                configuration: configuration
            )
            .onSurfaceTap { onReturnToCover?() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: player.currentSong?.id) {
            await updateInkForCurrentCover()
        }
    }

    /// 封面缓存就绪后按平均相对亮度决定墨色；阈值 0.58 经验上避开中间灰封面反复跳变。
    private func updateInkForCurrentCover() async {
        guard let song = player.currentSong else {
            prefersDarkInk = false
            return
        }
        _ = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 600)
        let luminance = ArtworkImageCache.shared.meanLuminance(for: song)
        prefersDarkInk = (luminance ?? 0.35) > 0.58
    }
}
