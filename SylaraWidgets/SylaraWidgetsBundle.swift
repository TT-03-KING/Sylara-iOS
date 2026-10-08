import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SylaraWidgetsBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingLiveActivity()
    }
}

struct NowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                        .font(.system(size: 13, weight: .bold))
                    Spacer()
                    Text(context.state.songTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }

                Text(context.state.lyric.isEmpty ? "暂无歌词" : context.state.lyric)
                    .font(.system(size: 20, weight: .bold))
                    .lineLimit(2)

                Text(context.state.artist)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding()
            .activityBackgroundTint(.black.opacity(0.86))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.lyric.isEmpty ? context.state.songTitle : context.state.lyric)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.artist)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
            } compactTrailing: {
                Text(context.state.songTitle)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
            }
            .keylineTint(.red)
        }
    }
}
