import CoreImage
import UIKit
import SwiftUI
import WidgetKit

@main
struct SylaraWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        HelloBoldWidget()
        HelloRoundedWidget()
        HelloSerifWidget()
        HelloScriptWidget()
        HelloMonoWidget()
    }
}

// MARK: - HELLO 字标样式（锁屏 1×2 装饰组件）

/// 每套都用系统自带字体，且都是斜体；不往 bundle 里塞字体文件。
/// 注册成多个独立 widget，添加小组件时可以逐个挑选喜欢的字样。
enum HelloWordmarkStyle: String, CaseIterable, Equatable {
    case bold
    case rounded
    case serif
    case script
    case mono

    /// 第一套沿用旧 kind，已经添加到锁屏的 HELLO 不会失联。
    var kind: String {
        self == .bold ? "SylaraHello" : "SylaraHello.\(rawValue)"
    }

    var displayName: String {
        switch self {
        case .bold: return "HELLO 粗斜"
        case .rounded: return "HELLO 圆润斜"
        case .serif: return "HELLO 衬线斜"
        case .script: return "HELLO 花体斜"
        case .mono: return "HELLO 等宽斜"
        }
    }

    var description: String {
        switch self {
        case .bold: return "系统无衬线粗斜体。"
        case .rounded: return "系统圆润无衬线斜体。"
        case .serif: return "系统衬线粗斜体。"
        case .script: return "系统手写花体。"
        case .mono: return "系统等宽粗斜体。"
        }
    }

    /// 候选 PostScript 字体名按优先级排列；全部缺失时用系统字体合成斜体。
    var font: Font {
        let names: [String]
        let size: CGFloat
        switch self {
        case .bold:
            names = ["Helvetica-BoldOblique", "Arial-BoldItalicMT"]
            size = 38
        case .rounded:
            names = ["AvenirNext-BoldItalic", "AvenirNext-DemiBoldItalic", "Arial-BoldItalicMT"]
            size = 38
        case .serif:
            names = ["Georgia-BoldItalic", "TimesNewRomanPS-BoldItalicMT"]
            size = 40
        case .script:
            names = ["SnellRoundhand-Bold", "SnellRoundhand"]
            size = 46
        case .mono:
            names = ["Courier-BoldOblique", "Menlo-BoldItalic"]
            size = 32
        }
        if let name = names.first(where: { UIFont(name: $0, size: size) != nil }) {
            // 候选本身已是 Oblique/Italic，不再叠合成斜体，避免双重倾斜。
            return .custom(name, size: size)
        }
        let design: Font.Design
        switch self {
        case .serif: design = .serif
        case .mono: design = .monospaced
        case .script, .rounded: design = .rounded
        case .bold: design = .default
        }
        return .system(size: size, weight: .bold, design: design).italic()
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

    var body: some View {
        Text("HELLO~")
            .font(style.font)
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .foregroundStyle(Color.primary)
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
            let step: TimeInterval = 15
            let slots = min(40, Int(ceil(remaining / step)))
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

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SylaraNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(snapshot: entry.snapshot, progress: entry.progress)
        }
        .configurationDisplayName("正在播放")
        .description("当前播放的歌曲与接下来的队列。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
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
        // 桌面恢复模糊封面 + 平均色的主题色背景；锁屏 accessory 保持磨砂。
        .widgetBackground(backdrop: widgetFamily == .accessoryRectangular
            ? AnyView(Rectangle().fill(.ultraThinMaterial))
            : AnyView(blurredCoverBackground(for: snapshot)))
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
        default:
            smallView
        }
    }

    private var titleText: some View {
        Text(snapshot.title)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
    }

    private var artistText: some View {
        Text(snapshot.artist)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.78))
            .lineLimit(1)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var coverImage: some View {
        if let image = CoverArtwork.image(for: snapshot) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                Image(systemName: "music.note")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    /// 桌面 2×2：大封面居上，歌名/歌手居中对齐在封面正下方。
    /// 尺寸用 GeometryReader 现场量——不用 WidgetKit 的 \.displaySize，
    /// 它在 Xcode 27 的显式模块编译下会让 @Environment 推不出 key path 类型。
    private var smallView: some View {
        GeometryReader { geo in
            let side = max(64, min(geo.size.width, geo.size.height) - 36)
            VStack(spacing: 0) {
                coverImage
                    .frame(width: side, height: side)
                Spacer(minLength: 2)
                titleText
                artistText
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 桌面 2×4：左边当前歌（封面 + 居中文字），右边接下来四首。
    /// 两侧都顶部对齐，让队列第一行封面与左侧大封面顶端齐平；
    /// 不再显示“接下来”标题，四行铺满右栏。
    private var mediumView: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 0) {
                coverImage
                    .frame(width: 112, height: 112)
                Spacer(minLength: 3)
                titleText
                artistText
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(snapshot.upcoming.prefix(4).enumerated()), id: \.offset) { _, song in
                    HStack(spacing: 7) {
                        queueCover(for: song)
                            .frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(song.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(song.artist)
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                    }
                    .frame(height: 26)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.vertical, 4)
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
    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.22))
                Capsule()
                    .fill(Color.primary.opacity(0.9))
                    .frame(width: geo.size.width * min(max(progress, 0), 1))
            }
        }
        .frame(height: 3)
        .padding(.top, 3)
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
