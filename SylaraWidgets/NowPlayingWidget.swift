import CoreImage
import UIKit
import SwiftUI
import WidgetKit

@main
struct SylaraWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        NowPlayingBlurredWidget()
        HelloBoldWidget()
        HelloRoundedWidget()
        HelloSerifWidget()
        HelloScriptWidget()
        HelloMonoWidget()
    }
}

// MARK: - HELLO 字标样式（锁屏 1×2 装饰组件）

/// 字标设计三要素：**粗字重**（细字在 1×2 小尺寸下糊成一团）、
/// **收紧字距**（字母咬合成一个整体标志，而不是五个散字）、
/// **渐变 + 柔光**（纯平白字发飘、显廉价）。全部用系统自带字体，
/// 不往 bundle 里塞字体文件；每套注册成独立 widget 供逐个挑选。
///
/// kind 保持稳定：旧的 "SylaraHello" 与 user 已添加的各套不会失联。
enum HelloWordmarkStyle: String, CaseIterable, Equatable {
    case bold
    case rounded
    case serif
    case script
    case mono

    var kind: String {
        self == .bold ? "SylaraHello" : "SylaraHello.\(rawValue)"
    }

    /// 5 套全部是「圆体加粗加斜」或「花体」的变体——用户认可的柔光圆体、
    /// 香槟花体原样保留，其余三套改成同族不同字重/配色的变体，不再出现
    /// Avenir / Courier / Georgia 这类几何硬角或衬线尖角字体。
    var displayName: String {
        switch self {
        case .bold: return "HELLO 银霞圆斜"
        case .rounded: return "HELLO 奶霜厚圆斜"
        case .serif: return "HELLO 柔光圆体"
        case .script: return "HELLO 香槟花体"
        case .mono: return "HELLO 玫瑰花体"
        }
    }

    var description: String {
        switch self {
        case .bold: return "圆体特粗斜，冷银渐变。"
        case .rounded: return "圆体加粗斜，奶霜暖渐变。"
        case .serif: return "圆体粗斜，柔和辉光。"
        case .script: return "手写花体，香槟金渐变。"
        case .mono: return "手写花体，玫瑰金渐变。"
        }
    }

    /// 圆体一律走系统 SF Pro Rounded（笔画末端全圆，无尖角）+ 合成斜体；
    /// 花体走系统 Snell Roundhand。都不依赖 bundle 里的字体文件。
    var font: Font {
        switch self {
        case .bold:
            return .system(size: 44, weight: .heavy, design: .rounded).italic()
        case .rounded:
            return .system(size: 46, weight: .black, design: .rounded).italic()
        case .serif:
            return .system(size: 42, weight: .bold, design: .rounded).italic()
        case .script, .mono:
            let size: CGFloat = self == .script ? 50 : 52
            if let name = ["SnellRoundhand-Bold", "SnellRoundhand"]
                .first(where: { UIFont(name: $0, size: size) != nil }) {
                return .custom(name, size: size)
            }
            return .system(size: size, weight: .bold, design: .rounded).italic()
        }
    }

    /// 负字距让字母互相咬合。花体本身连笔，收得最少。
    var kerning: CGFloat {
        switch self {
        case .bold: return -2.0
        case .rounded: return -2.4
        case .serif: return -1.4
        case .script: return -0.6
        case .mono: return -0.4
        }
    }

    /// 渐变填充：深色锁屏用亮色渐变，浅色锁屏反转成深色，保证两种模式都清晰。
    func gradient(_ scheme: ColorScheme) -> LinearGradient {
        let stops: [Color]
        switch scheme {
        case .dark:
            switch self {
            case .bold: stops = [.white, Color(red: 0.84, green: 0.88, blue: 0.98)]
            case .rounded: stops = [Color(red: 1.0, green: 0.99, blue: 0.95), Color(red: 0.95, green: 0.88, blue: 0.72)]
            case .serif: stops = [.white, Color(red: 0.79, green: 0.84, blue: 1.0)]
            case .script: stops = [Color(red: 1.0, green: 0.95, blue: 0.82), Color(red: 0.91, green: 0.77, blue: 0.46)]
            case .mono: stops = [Color(red: 1.0, green: 0.88, blue: 0.92), Color(red: 0.92, green: 0.60, blue: 0.70)]
            }
        case .light:
            switch self {
            case .bold: stops = [Color(red: 0.16, green: 0.18, blue: 0.26), Color(red: 0.34, green: 0.38, blue: 0.50)]
            case .rounded: stops = [Color(red: 0.28, green: 0.24, blue: 0.18), Color(red: 0.48, green: 0.40, blue: 0.28)]
            case .serif: stops = [Color(red: 0.15, green: 0.19, blue: 0.32), Color(red: 0.36, green: 0.42, blue: 0.58)]
            case .script: stops = [Color(red: 0.46, green: 0.32, blue: 0.12), Color(red: 0.68, green: 0.51, blue: 0.20)]
            case .mono: stops = [Color(red: 0.48, green: 0.22, blue: 0.32), Color(red: 0.70, green: 0.40, blue: 0.50)]
            }
        @unknown default:
            stops = [.white, .white.opacity(0.8)]
        }
        return LinearGradient(colors: stops, startPoint: .top, endPoint: .bottom)
    }

    /// 柔光半径与颜色：深色模式用白色辉光提亮，浅色模式用深色轻阴影压边。
    func glow(_ scheme: ColorScheme) -> (color: Color, radius: CGFloat) {
        switch scheme {
        case .dark:
            switch self {
            case .script:
                return (Color(red: 1.0, green: 0.82, blue: 0.42).opacity(0.35), 8)
            case .mono:
                return (Color(red: 1.0, green: 0.62, blue: 0.74).opacity(0.32), 8)
            default:
                return (Color.white.opacity(0.30), 8)
            }
        case .light:
            return (Color.black.opacity(0.16), 4)
        @unknown default:
            return (Color.white.opacity(0.20), 6)
        }
    }
}

/// Widget 协议要求无参 `init()`，所以每种字样各用一个独立的 Widget 类型，
/// 而不是给同一个类型加 style 存储属性（那会丢掉合成的无参初始化器）。
private func helloConfiguration(_ style: HelloWordmarkStyle) -> some WidgetConfiguration {
    StaticConfiguration(kind: style.kind, provider: HelloProvider()) { _ in
        HelloWidgetView(style: style)
    }
    .configurationDisplayName(style.displayName)
    .description(style.description)
    .supportedFamilies([.accessoryRectangular])
}

struct HelloBoldWidget: Widget {
    var body: some WidgetConfiguration { helloConfiguration(.bold) }
}

struct HelloRoundedWidget: Widget {
    var body: some WidgetConfiguration { helloConfiguration(.rounded) }
}

struct HelloSerifWidget: Widget {
    var body: some WidgetConfiguration { helloConfiguration(.serif) }
}

struct HelloScriptWidget: Widget {
    var body: some WidgetConfiguration { helloConfiguration(.script) }
}

struct HelloMonoWidget: Widget {
    var body: some WidgetConfiguration { helloConfiguration(.mono) }
}

private struct HelloProvider: TimelineProvider {
    func placeholder(in context: Context) -> HelloEntry { HelloEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (HelloEntry) -> Void) {
        completion(HelloEntry(date: Date()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<HelloEntry>) -> Void) {
        // 静态装饰：一个永不过期的 entry，不产生任何刷新开销。
        completion(Timeline(entries: [HelloEntry(date: Date())], policy: .never))
    }
}

private struct HelloEntry: TimelineEntry {
    let date: Date
}

private struct HelloWidgetView: View {
    let style: HelloWordmarkStyle
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text("HELLO~")
            .font(style.font)
            .kerning(style.kerning)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(style.gradient(colorScheme))
            .shadow(color: style.glow(colorScheme).color, radius: style.glow(colorScheme).radius)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .containerBackground(for: .widget) {
                Rectangle().fill(.ultraThinMaterial)
            }
    }
}

// MARK: - 数据源

/// 快照驱动的 Timeline：数据靠主 App 写快照 + reload 请求。播放中额外预排
/// 一串 entry 让锁屏进度条随时间推进；暂停/无时长时只给一条，不做无效刷新。
struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        let snapshot = WidgetSnapshotStore.read() ?? WidgetSnapshot()
        return NowPlayingEntry(date: Date(), snapshot: snapshot)
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        let snapshot = WidgetSnapshotStore.read() ?? WidgetSnapshot()
        completion(NowPlayingEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let snapshot = WidgetSnapshotStore.read() ?? WidgetSnapshot()
        let now = Date()
        var entries: [NowPlayingEntry] = []

        // 播放中预排一串 entry，让锁屏横条随时间推进，主 App 不用每 0.2 s 写盘。
        // 切歌 / 播放暂停 / seek 时主 App 会重写快照并 reload，这里随即重新排。
        if snapshot.isPlaying, snapshot.playbackDuration > 0 {
            let elapsed = snapshot.playbackPosition + max(0, now.timeIntervalSince(snapshot.updatedAt))
            let remaining = max(0, snapshot.playbackDuration - elapsed)
            // 5 秒一格：15 秒一格时横条会明显“一顿一顿”，视觉上像延迟。
            // 条目上限同步放宽，避免长歌后半段没有预排条目。
            let step: TimeInterval = 5
            let slots = min(120, Int(ceil(remaining / step)))
            for index in 0...slots {
                let date = now.addingTimeInterval(Double(index) * step)
                let position = snapshot.playbackPosition + max(0, date.timeIntervalSince(snapshot.updatedAt))
                if position >= snapshot.playbackDuration { break }
                entries.append(NowPlayingEntry(date: date, snapshot: snapshot))
            }
        }
        if entries.isEmpty {
            entries.append(NowPlayingEntry(date: now, snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .after(entries.last!.date)))
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot

    /// 由“快照写入时的播放位置 + entry 排定时刻”推算的进度，范围 0...1。
    var progress: Double {
        guard snapshot.playbackDuration > 0 else { return 0 }
        let elapsed = snapshot.playbackPosition + max(0, date.timeIntervalSince(snapshot.updatedAt))
        return min(max(elapsed / snapshot.playbackDuration, 0), 1)
    }
}

// MARK: - Widget 声明

/// 2×2 两套可选样式。Widget 协议要求无参 init，所以各用独立 Widget 类型，
/// 通过枚举参数把样式传给同一个视图实现。
enum SmallWidgetStyle {
    /// 封面放大到与组件完全等大，只有一层封面，文字压在封面底部。
    case coverFillsWidget
    /// 底层高斯模糊封面做背景，上层保持方框封面 + 下方文字。
    case blurredBackdrop
}

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SylaraNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(
                snapshot: entry.snapshot,
                progress: entry.progress,
                smallStyle: .coverFillsWidget
            )
        }
        .configurationDisplayName("正在播放")
        .description("当前播放的歌曲与接下来的队列。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

/// 第二套 2×2：高斯模糊封面铺底，上层方框封面 + 文字，避免两层清晰封面重叠。
struct NowPlayingBlurredWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SylaraNowPlayingBlurred", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(
                snapshot: entry.snapshot,
                progress: entry.progress,
                smallStyle: .blurredBackdrop
            )
        }
        .configurationDisplayName("正在播放 · 模糊底")
        .description("2×2 高斯模糊封面打底，上层方形封面。")
        .supportedFamilies([.systemSmall])
    }
}

// MARK: - 封面与取色

/// 封面字节与平均色的进程内缓存。
///
/// 缓存 key **必须带快照的 updatedAt**：封面文件名固定（widget-artwork.png），
/// 切歌后文件内容被主 App 覆盖，而扩展进程一直活着——按文件名缓存会把第一首
/// 歌的图一直用下去，封面和背景全部停在第一首。updatedAt 在每次写快照时刷新，
/// key 变了缓存自然失效。
enum CoverArtwork {
    private static let imageCache = NSCache<NSString, UIImage>()
    private static let colorCache = NSCache<NSString, UIColor>()

    private static func cacheKey(_ file: String, snapshot: WidgetSnapshot, prefix: String) -> NSString {
        // 毫秒 + 歌曲 id：同一秒内连续切歌时，秒级时间戳会让缓存命中上一首
        // 的封面，表现为“歌已经换了、组件还显示上一首”。
        let stamp = Int(snapshot.updatedAt.timeIntervalSince1970 * 1000)
        return "\(prefix)|\(file)|\(snapshot.songID ?? "-")|\(stamp)" as NSString
    }

    static func image(for snapshot: WidgetSnapshot) -> UIImage? {
        guard let file = snapshot.artworkFile else { return nil }
        return image(named: file, in: snapshot)
    }

    /// 按文件名取图（2×4 队列封面用），缓存同样带快照版本戳。
    static func image(named file: String, in snapshot: WidgetSnapshot) -> UIImage? {
        guard let url = WidgetSnapshotStore.existingArtworkURL(for: file) else { return nil }
        let key = cacheKey(file, snapshot: snapshot, prefix: "img")
        if let cached = imageCache.object(forKey: key) { return cached }
        let image = UIImage(contentsOfFile: url.path)
        if let image { imageCache.setObject(image, forKey: key) }
        return image
    }

    /// 封面的平均色（CIAverageColor）。
    static func tint(for snapshot: WidgetSnapshot) -> Color {
        guard let image = image(for: snapshot) else { return Color(white: 0.16) }
        let key = cacheKey(snapshot.artworkFile ?? "none", snapshot: snapshot, prefix: "tint")
        if let cached = colorCache.object(forKey: key) {
            return Color(cached)
        }
        var rgba = [UInt8](repeating: 0, count: 4)
        if let input = CIImage(image: image),
           let filter = CIFilter(name: "CIAverageColor", parameters: [kCIInputImageKey: input]),
           let output = filter.outputImage {
            let context = CIContext(options: [.workingColorSpace: kCFNull as Any])
            context.render(
                output,
                toBitmap: &rgba,
                rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: nil
            )
        }
        // 全黑封面等极端情况兜底一个中性色——比原来的 0.16 亮一档。
        let minComponent = min(rgba[0], min(rgba[1], rgba[2]))
        let color: UIColor
        if minComponent < 12 {
            color = UIColor(white: 0.30, alpha: 1)
        } else {
            // 平均色整体偏暗（暗色封面尤其明显），做一次 gamma 提亮，
            // 保留色相的同时把桌面背景从“发黑”拉到“有色”。
            func lifted(_ byte: UInt8) -> CGFloat {
                min(1, pow(CGFloat(byte) / 255, 0.78) * 1.10)
            }
            color = UIColor(
                red: lifted(rgba[0]),
                green: lifted(rgba[1]),
                blue: lifted(rgba[2]),
                alpha: 1
            )
        }
        colorCache.setObject(color, forKey: key)
        return Color(color)
    }
}

// MARK: - 视图

struct NowPlayingWidgetView: View {
    let snapshot: WidgetSnapshot
    var progress: Double = 0
    var smallStyle: SmallWidgetStyle = .coverFillsWidget
    @Environment(\.widgetFamily) private var widgetFamily

    var body: some View {
        Group {
            if snapshot.title.isEmpty && snapshot.artist.isEmpty {
                // 没有快照：音符 + 字标占位。
                musicNotePlaceholder
            } else {
                content
            }
        }
        // 背景按 family / 样式分开：满铺 2×2 把封面直接放进 containerBackground
        // 才能真正贴到组件四边（body 内容会被系统内缩）；模糊底 2×2 是
        // 「高斯模糊封面 + 上层方封面」；2×4 用主题色；锁屏保持磨砂。
        .widgetBackground(backdrop: widgetBackdrop)
        .widgetURL(URL(string: "sylara://nowplaying"))
    }

    /// 模糊封面打底 + 平均色罩一层，保证文字可读。
    private func blurredCoverBackground(for snapshot: WidgetSnapshot) -> some View {
        ZStack {
            if let image = CoverArtwork.image(for: snapshot) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 42)
                    .overlay(CoverArtwork.tint(for: snapshot).opacity(0.42))
                    .saturation(1.25)
            } else {
                CoverArtwork.tint(for: snapshot)
                    .opacity(0.85)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private var content: some View {
        switch widgetFamily {
        case .systemMedium:
            mediumView
        case .accessoryRectangular:
            lockScreenView
        case .systemSmall:
            switch smallStyle {
            case .coverFillsWidget: smallCoverFillView
            case .blurredBackdrop: smallBlurredBackdropView
            }
        default:
            smallCoverFillView
        }
    }

    private var titleText: some View {
        Text(snapshot.title)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
            .frame(maxWidth: .infinity)
    }

    private var artistText: some View {
        Text(snapshot.artist)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.86))
            .lineLimit(1)
            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
            .frame(maxWidth: .infinity)
    }

    /// 容器背景按样式分流：
    /// - 满铺 2×2：封面 + 底部渐变直接作为 containerBackground 铺满整个组件。
    /// - 模糊底 2×2：高斯模糊封面铺底，上层才是方形封面 + 文字。
    /// - 2×4：右栏用封面平均色做主题色；锁屏 accessory 保持磨砂。
    @ViewBuilder
    private var widgetBackdrop: some View {
        if widgetFamily == .accessoryRectangular {
            Rectangle().fill(.ultraThinMaterial)
        } else if widgetFamily == .systemSmall && smallStyle == .coverFillsWidget {
            // iOS 17+ 的 containerBackground 才真正铺满整个组件外形；body 内容
            // 会被系统留出一圈内边距。把封面和底部渐变直接放进背景层，才能
            // 让封面贴到组件四边，不在底部/四周露出平均色灰框。
            ZStack {
                coverImage
                    .clipped()
                LinearGradient(
                    colors: [.clear, .black.opacity(0.82)],
                    startPoint: .center,
                    endPoint: .bottom
                )
            }
        } else if widgetFamily == .systemSmall && smallStyle == .blurredBackdrop {
            blurredCoverBackground(for: snapshot)
        } else {
            CoverArtwork.tint(for: snapshot)
        }
    }

    /// 封面只负责铺满父视图，不再自己裁圆角——圆角统一由外层
    /// `ContainerRelativeShape()` 处理，才能和组件外形严丝合缝。
    @ViewBuilder
    private var coverImage: some View {
        if let image = CoverArtwork.image(for: snapshot) {
            Image(uiImage: image)
                .resizable()
                // scaledToFill 会等比放大后居中裁切，不会把方图拉成长图；
                // 每条封面视图自己配明确的 frame + clipped() 决定裁切框。
                .scaledToFill()
        } else {
            CoverArtwork.tint(for: snapshot)
        }
    }

    /// 2×2 样式一：封面与底部渐变已放在 `widgetBackdrop`（真正贴满组件边缘），
    /// 这里只负责把歌名/歌手压在封面底部，不再画第二层封面，否则会被系统
    /// 内容内边距缩进一圈，露出灰色的平均色外框。
    private var smallCoverFillView: some View {
        VStack(spacing: 2) {
            titleText
            artistText
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    /// 2×2 样式二：高斯模糊封面铺底，上层是独立的方形封面 + 下方文字，
    /// 两层有明确的虚实关系，不再是两张清晰封面叠在一起。
    private var smallBlurredBackdropView: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height) * 0.68
            VStack(spacing: 6) {
                coverImage
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                VStack(spacing: 2) {
                    titleText
                    artistText
                }
                .padding(.horizontal, 8)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// 桌面 2×4：左边当前歌封面铺满整栏（零留白），文字压在封面底部；
    /// 右边接下来四首。队列四行等分整栏高度，行内封面同步放大到接近行高。
    private var mediumView: some View {
        GeometryReader { geo in
            let gap: CGFloat = 8
            let columnWidth = max(0, (geo.size.width - gap) / 2)
            let rowHeight = geo.size.height / 4

            HStack(alignment: .top, spacing: gap) {
                ZStack(alignment: .bottom) {
                    coverImage
                        .frame(width: columnWidth, height: geo.size.height)
                        .clipped()
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.82)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    VStack(spacing: 2) {
                        titleText
                        artistText
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 18)
                }
                .frame(width: columnWidth, height: geo.size.height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(snapshot.upcoming.prefix(4).enumerated()), id: \.offset) { _, song in
                        HStack(spacing: 10) {
                            queueCover(for: song)
                                .frame(width: rowHeight - 4, height: rowHeight - 4)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(song.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(song.artist)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.72))
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .leading)
                    }
                }
                .frame(width: columnWidth)
                .frame(maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// 队列里每首歌的小封面（异步导出到 App Group，还没写好时显示音符占位）。
    @ViewBuilder
    private func queueCover(for song: WidgetSnapshot.UpcomingSong) -> some View {
        if let file = song.artworkFile, let image = CoverArtwork.image(named: file, in: snapshot) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.16))
                Image(systemName: "music.note")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    /// 锁屏 1×2：不要封面，歌名/歌手居中、加大加粗，下方一条无数字进度横条。
    private var lockScreenView: some View {
        VStack(spacing: 1) {
            Text(snapshot.title)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(snapshot.artist)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if snapshot.playbackDuration > 0 {
                progressBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 纯横条，不显示任何数字；填充宽度由时间线推算出的 progress 决定。
    /// 短而粗：1×2 宽度有限，满宽细条既显眼又容易和文字挤在一起。
    private var progressBar: some View {
        let width: CGFloat = 84
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(0.24))
            Capsule()
                .fill(Color.primary.opacity(0.92))
                .frame(width: width * min(max(progress, 0), 1))
        }
        .frame(width: width, height: 5)
        .padding(.top, 4)
    }

    /// 没有快照时的占位：音符 + 字标。
    @ViewBuilder
    private var musicNotePlaceholder: some View {
        if widgetFamily == .accessoryRectangular {
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 14, weight: .semibold))
                Text("Sylara")
                    .font(.system(size: 13, weight: .bold))
            }
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        } else {
            VStack(spacing: 7) {
                Image(systemName: "music.note")
                    .font(.system(size: 26, weight: .semibold))
                Text("Sylara")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.6)
            }
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// 扩展 target 最低 iOS 17：containerBackground 无需可用性检查。
/// 参数名刻意避开 `background`——否则遮蔽 SwiftUI 自带的 `.background()`。
private extension View {
    @ViewBuilder
    func widgetBackground(backdrop: some View) -> some View {
        containerBackground(for: .widget) {
            backdrop
        }
    }
}
