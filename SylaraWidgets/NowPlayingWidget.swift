import CoreImage
import UIKit
import SwiftUI
import WidgetKit

@main
struct SylaraWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        HelloWidget()
    }
}

// MARK: - HELLO 字标样式（锁屏 1×2 装饰组件）

/// 斜体花字 "HELLO~"，占满 1×2，磨砂底。作为独立 widget 出现在添加列表里，
/// 和"正在播放"并存，不依赖快照。
struct HelloWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SylaraHello", provider: HelloProvider()) { entry in
            HelloWidgetView()
        }
        .configurationDisplayName("HELLO 字标")
        .description("斜体花字装饰，占满锁屏 1×2。")
        .supportedFamilies([.accessoryRectangular])
    }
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
    var body: some View {
        Text("HELLO~")
            .font(helloFont)
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .containerBackground(for: .widget) {
                Rectangle().fill(.ultraThinMaterial)
            }
    }

    /// 系统自带手写花体：Snell Roundhand 最接近参考图的粗斜花字，
    /// 没有则用粗斜体系统字兜底。都不需要往 bundle 里塞字体文件。
    private var helloFont: Font {
        if UIFont(name: "SnellRoundhand-Bold", size: 34) != nil {
            return .custom("SnellRoundhand-Bold", size: 34).italic()
        }
        if UIFont(name: "SnellRoundhand", size: 34) != nil {
            return .custom("SnellRoundhand", size: 34).italic()
        }
        return .system(size: 30, weight: .black, design: .rounded).italic()
    }
}

// MARK: - 数据源

/// 快照驱动的 Timeline：数据全靠主 App 写快照 + reload 请求，这里拿到什么
/// 显示什么，时间线永远"到时间线末尾再要一次"，没有定时刷新的电量开销。
struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(snapshot: WidgetSnapshotStore.read() ?? WidgetSnapshot())
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(NowPlayingEntry(snapshot: WidgetSnapshotStore.read() ?? WidgetSnapshot()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let entry = NowPlayingEntry(snapshot: WidgetSnapshotStore.read() ?? WidgetSnapshot())
        // atEnd：快照更新时会主动 reload，不靠时间线自己滚动。
        completion(Timeline(entries: [entry], policy: .atEnd))
    }
}

struct NowPlayingEntry: TimelineEntry {
    let date: Date = Date()
    let snapshot: WidgetSnapshot
}

// MARK: - Widget 声明

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SylaraNowPlaying", provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(snapshot: entry.snapshot)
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
        let stamp = Int(snapshot.updatedAt.timeIntervalSince1970)
        return "\(prefix)|\(file)|\(stamp)" as NSString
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
        // 全黑封面等极端情况兜底一个中性深色。
        let minComponent = min(rgba[0], min(rgba[1], rgba[2]))
        let color: UIColor
        if minComponent < 12 {
            color = UIColor(white: 0.16, alpha: 1)
        } else {
            color = UIColor(
                red: CGFloat(rgba[0]) / 255,
                green: CGFloat(rgba[1]) / 255,
                blue: CGFloat(rgba[2]) / 255,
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
            .foregroundStyle(Color.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity)
    }

    private var artistText: some View {
        Text(snapshot.artist)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.secondary)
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

    /// 桌面 2×4：左边当前歌（封面 + 居中文字），右边接下来前三首。
    private var mediumView: some View {
        HStack(spacing: 16) {
            VStack(spacing: 0) {
                coverImage
                    .frame(width: 112, height: 112)
                Spacer(minLength: 3)
                titleText
                artistText
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .bold))
                    Text("接下来")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(Color.secondary)
                ForEach(Array(snapshot.upcoming.prefix(3).enumerated()), id: \.offset) { _, song in
                    HStack(spacing: 7) {
                        queueCover(for: song)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(song.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Text(song.artist)
                                .font(.system(size: 10))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
                    .fill(Color.primary.opacity(0.10))
                Image(systemName: "music.note")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    /// 锁屏 1×2：不要封面，歌名/歌手居中、加大加粗。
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            .foregroundStyle(Color.secondary)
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
