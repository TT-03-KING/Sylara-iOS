import Foundation

struct LyricWord: Codable, Hashable, Identifiable {
    var id = UUID()
    var startTime: TimeInterval
    var endTime: TimeInterval
    var text: String
    /// TTML 和声/背景人声：界面可以画得更小更暗。
    var isBackground: Bool? = nil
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

    /// Index of the line that is playing at `time`.
    ///
    /// Binary search requires the lines to be strictly ordered, but karaoke LRC
    /// routinely starts the next line on the exact instant the previous one ends
    /// (its last word timestamp equals the next line's first). Two lines could
    /// therefore carry the same `startTime`, and with an equal key the search
    /// could land on either — or, with a few of them, on a line several places
    /// away. Adjacent lines are ordered by `sourceOrder` in that case, and the
    /// search is made total by comparing on the same pair the document is sorted
    /// with.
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
        // A gap longer than the line's own length is an instrumental or a pause:
        // advance to the next line once it has started rather than holding the
        // previous one on screen through it.
        if time > lines[result].endTime + 1.2, result < lines.count - 1 {
            return min(result + 1, lines.count - 1)
        }
        return result
    }

    /// The line index to highlight, tolerating documents whose timestamps are not
    /// strictly increasing.
    ///
    /// This is the lookup the lyric view uses. It never trusts the array position
    /// to be meaningful: the answer is the line whose own `startTime` is the
    /// latest one not after `time`, which is exactly "the line at this moment"
    /// even when two lines share a timestamp.
    func stableLineIndex(at time: TimeInterval) -> Int? {
        guard !lines.isEmpty else { return nil }
        var best: Int?
        var bestStart = -TimeInterval.greatestFiniteMagnitude
        var bestOrder = Int.min
        for (index, line) in lines.enumerated() {
            if line.startTime <= time,
               line.startTime > bestStart
                || (line.startTime == bestStart && line.sourceOrder >= bestOrder) {
                best = index
                bestStart = line.startTime
                bestOrder = line.sourceOrder
            }
        }
        guard let best else { return nil }
        if time > lines[best].endTime + 1.2, best < lines.count - 1 {
            return min(best + 1, lines.count - 1)
        }
        return best
    }
}

struct LyricsMetadata: Codable, Hashable {
    var title: String?
    var artist: String?
    var album: String?
    var offset: TimeInterval

    static let empty = LyricsMetadata(title: nil, artist: nil, album: nil, offset: 0)
}
