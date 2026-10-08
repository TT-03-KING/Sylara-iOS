import ActivityKit
import Foundation

@MainActor
final class NowPlayingLiveActivityManager {
    static let shared = NowPlayingLiveActivityManager()

    private var activity: Activity<NowPlayingActivityAttributes>?
    private var lastLyric = ""
    private var lastSongID: UUID?

    private init() {}

    func update(song: Song, lyric: String?, isPlaying: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard isPlaying || activity != nil else { return }
        let cleanLyric = lyric?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if lastSongID == song.id,
           lastLyric == cleanLyric,
           activity != nil {
            return
        }

        let state = NowPlayingActivityAttributes.ContentState(
            songTitle: song.title,
            artist: song.displayArtist,
            lyric: cleanLyric,
            isPlaying: isPlaying
        )

        if let activity {
            lastSongID = song.id
            lastLyric = cleanLyric
            Task {
                await activity.update(
                    ActivityContent(state: state, staleDate: nil)
                )
            }
            return
        }

        do {
            activity = try Activity.request(
                attributes: NowPlayingActivityAttributes(startedAt: Date()),
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            lastSongID = song.id
            lastLyric = cleanLyric
        } catch {
            AppLog.log("Live Activity start failed: \(error.localizedDescription)")
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        lastSongID = nil
        lastLyric = ""
        Task {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
