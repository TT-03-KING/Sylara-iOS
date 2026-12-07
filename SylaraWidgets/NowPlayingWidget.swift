import CoreImage
import UIKit
import SwiftUI
import WidgetKit

@main
struct SylaraWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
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

/// 封面字节与平均色的进程内缓存：小组件每次渲染都读文件 + 解码的话，
/// 系统预览阶段就会连续几十次磁盘 IO。
enum CoverArtwork {
    private static let imageCache = NSCache<NSString, UIImage>()
    private static let colorCache = NSCache<NSString, UIColor>()

    static func image(for snapshot: WidgetSnapshot) -> UIImage? {
        guard let file = snapshot.artworkFile,
              let container = WidgetSnapshotStore.containerURL else { return nil }
        let key = file as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        let image = UIImage(contentsOfFile: container.appendingPathComponent(file).path)
        if let image { imageCache.setObject(image, forKey: key) }
        return image
    }

    /// 封面的平均色（CIAverageColor）：做小组件的背景主色。
    static func tint(for snapshot: WidgetSnapshot) -> Color {
        guard let image = image(for: snapshot) else { return Color(white: 0.16) }
        let key = (snapshot.artworkFile ?? "none") as NSString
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
                // 没有快照：只给模糊底 + 音符，不放说明文字。
                musicNotePlaceholder
            } else {
                content
            }
        }
        // 锁屏 accessory 形态由系统单色渲染、透明底即可；桌面形态用模糊封面打底。
        .widgetBackground(backdrop: widgetFamily == .accessoryRectangular
            ? AnyView(Color.clear)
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

    private var musicNotePlaceholder: some View {
        Image(systemName: "music.note")
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private var statusIcon: some View {
        Image(systemName: snapshot.isPlaying ? "play.fill" : "pause.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.8))
    }

    private var titleText: some View {
        Text(snapshot.title)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
    }

    private var artistText: some View {
        Text(snapshot.artist)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.8))
            .lineLimit(1)
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
    }

    @ViewBuilder
    private var coverImage: some View {
        if let image = CoverArtwork.image(for: snapshot) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(0.14))
                Image(systemName: "music.note")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    /// 桌面 2×2：封面 + 歌名 + 歌手，无其他说明。
    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            coverImage
                .frame(width: 62, height: 62)
            HStack(spacing: 5) {
                statusIcon
                titleText
            }
            artistText
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// 桌面 2×4：左边当前歌，右边接下来前三首。
    private var mediumView: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                coverImage
                    .frame(width: 76, height: 76)
                HStack(spacing: 5) {
                    statusIcon
                    titleText
                }
                artistText
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .bold))
                    Text("接下来")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(.white.opacity(0.72))
                ForEach(Array(snapshot.upcoming.prefix(3).enumerated()), id: \.offset) { _, song in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                        Text(song.artist)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 锁屏 1×2（accessoryRectangular）：歌名 + 歌手 + 状态。
    /// 锁屏是单色渲染环境，文字跟随系统主色，不加白字阴影。
    private var lockScreenView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                statusIcon
                Text(snapshot.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            Text(snapshot.artist)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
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
