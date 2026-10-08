import ActivityKit
import Foundation

struct NowPlayingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var songTitle: String
        var artist: String
        var lyric: String
        var isPlaying: Bool
    }

    var startedAt: Date
}
