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
        NowPlayingEntry(snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(NowPlayingEntry(snapshot: WidgetSnapshotStore.read() ?? .placeholder))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let entry = NowPlayingEntry(snapshot: WidgetSnapshotStore.read() ?? .placeholder)
        // atEnd：快照更新时会主动 reload，不靠时间线自己滚动。
        completion(Timeline(entries: [entry], policy: .atEnd))
    }
}

extension WidgetSnapshot {
    /// 没有快照（App Group 不可用 / 从未播放）时的占位。
    static let placeholder = WidgetSnapshot(
        title: "打开 Sylara",
        artist: "播放歌曲后这里会更新",
        isPlaying: false
    )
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

// MARK: - 视图

private let deepLinkURL = URL(string: "sylara://nowplaying")

struct NowPlayingWidgetView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.widgetFamily) private var widgetFamily

    var body: some View {
        switch snapshot.title.isEmpty && snapshot.artist.isEmpty {
        case true:
            placeholderView
        case false:
            content
        }
    }

    private var placeholderView: some View {
        Text("打开 Sylara 更新小组件")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .widgetBackground()
    }

    @ViewBuilder
    private var content: some View {
        switch widgetFamily {
        case .systemSmall:
            smallView.widgetURL(deepLinkURL)
        case .systemMedium:
            mediumView.widgetURL(deepLinkURL)
        case .accessoryRectangular:
            lockScreenView.widgetURL(deepLinkURL)
        default:
            smallView.widgetURL(deepLinkURL)
        }
    }

    private var placeholderImage: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.2))
            Image(systemName: "music.note")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var coverImage: some View {
        if let file = snapshot.artworkFile,
           let container = WidgetSnapshotStore.containerURL,
           let image = UIImage(contentsOfFile: container.appendingPathComponent(file).path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            placeholderImage
        }
    }

    private var statusIcon: some View {
        Image(systemName: snapshot.isPlaying ? "play.fill" : "pause.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    /// 桌面 2×2：封面 + 歌名 + 歌手。
    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                coverImage
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 2) {
                    statusIcon
                    Spacer(minLength: 0)
                }
            }
            Text(snapshot.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Text(snapshot.artist)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetBackground()
    }

    /// 桌面 2×4：左边封面与当前歌，右边"接下来"的前三首。
    private var mediumView: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                coverImage
                    .frame(width: 74, height: 74)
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
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 10, weight: .semibold))
                    Text("接下来")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                ForEach(Array(snapshot.upcoming.prefix(3).enumerated()), id: \.offset) { _, song in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Text(song.artist)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if snapshot.upcoming.isEmpty {
                    Text("队列播完啦")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .widgetBackground()
    }

    /// 锁屏 1×2（accessoryRectangular）：歌名 + 歌手 + 状态。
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
        .widgetBackground()
    }
}

/// iOS 17 起 widget content 由系统容器处理背景；17 以下需要自带背景。
/// 兼容写法：17+ 给透明背景，由系统绘制。
private extension View {
    @ViewBuilder
    func widgetBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            containerBackground(for: .widget) {
                Color.clear
            }
        } else {
            self
        }
    }
}
