import Foundation

struct LyricWord: Codable, Hashable, Identifiable {
    var id = UUID()
    var startTime: TimeInterval
    var endTime: TimeInterval
    var text: String
}

struct LyricLine: Codable, Hashable, Identifiable {
    var id = UUID()
    var startTime: TimeInterval
    var endTime: TimeInterval
    var text: String
    var translation: String?
    var words: [LyricWord]
    var sourceOrder: Int

    var duration: TimeInterval {
        max(0, endTime - startTime)
    }

    /// The line is worth a karaoke highlight only when its words carry timing the
    /// file itself provided.
    ///
    /// A single word spanning the whole line is not karaoke, and neither is the
    /// evenly spread estimate the parser generates for lines without word
    /// timestamps — the first word of that estimate starts exactly at the line's
    /// start and the rest are interpolated. See `LyricsParser.hasExplicitWordTiming`.
    var isWordTimed: Bool {
        words.count > 1 && words.contains { $0.startTime > startTime + 0.001 }
    }
}

struct LyricsDocument: Codable, Hashable {
    var metadata: [String: String]
    var lines: [LyricLine]

    static let empty = LyricsDocument(metadata: [:], lines: [])

    func lineIndex(at time: TimeInterval) -> Int? {
        guard !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        var result: Int?

        while low <= high {
            let middle = (low + high) / 2
            if lines[middle].startTime <= time {
                result = middle
                low = middle + 1
            } else {
                high = middle - 1
            }
        }

        guard let result else { return nil }
        let line = lines[result]
        if time > line.endTime + 1.2, result < lines.count - 1 {
            return min(result + 1, lines.count - 1)
        }
        return result
    }
}

struct LyricsMetadata: Codable, Hashable {
    var title: String?
    var artist: String?
    var album: String?
    var offset: TimeInterval

    static let empty = LyricsMetadata(title: nil, artist: nil, album: nil, offset: 0)
}
