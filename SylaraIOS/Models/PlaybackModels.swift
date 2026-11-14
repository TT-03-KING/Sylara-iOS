import Foundation

enum PlaybackMode: String, Codable, CaseIterable, Identifiable {
    case sequential
    case trueRandom
    case stableRandom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sequential:
            return "顺序播放"
        case .trueRandom:
            return "真随机"
        case .stableRandom:
            return "固定随机"
        }
    }

    /// One line explaining what the mode actually does. "随机" and "固定随机"
    /// were indistinguishable in the settings list, which is why they needed a
    /// description rather than a shorter name.
    var detail: String {
        switch self {
        case .sequential:
            return "按队列顺序一首一首播放"
        case .trueRandom:
            return "每次切歌都重新随机整个队列"
        case .stableRandom:
            return "随机一次后队列固定，切歌不再改变顺序"
        }
    }

    var icon: String {
        switch self {
        case .sequential:
            return "arrow.right"
        case .trueRandom:
            return "shuffle"
        case .stableRandom:
            return "shuffle.circle"
        }
    }
}

enum RepeatMode: String, Codable, CaseIterable, Identifiable {
    case off
    case all
    case one

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:
            return "不循环"
        case .all:
            return "列表循环"
        case .one:
            return "单曲循环"
        }
    }

    var icon: String {
        switch self {
        case .off:
            return "arrow.right"
        case .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }
}

/// One row of the "接下来" list: the song and where it sits in `queue`.
///
/// The index is carried rather than inferred from the row's position, because
/// in list repeat the upcoming list is a cycle — the already-played part is
/// appended after the upcoming part — so a row's position no longer equals its
/// index in the queue. Tapping a row hands this index straight to
/// `playQueueIndex`.
struct QueueEntry: Identifiable {
    let index: Int
    let song: Song

    var id: UUID { song.id }
}

struct ImportProgress: Equatable {
    var title: String
    var completed: Int
    var total: Int
    /// Cover of the song currently being scanned, for the import animation.
    var artworkData: Data? = nil

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(completed) / Double(total))
    }

    static func == (lhs: ImportProgress, rhs: ImportProgress) -> Bool {
        lhs.title == rhs.title
            && lhs.completed == rhs.completed
            && lhs.total == rhs.total
            && lhs.artworkData?.count == rhs.artworkData?.count
    }
}

struct AppErrorPresentation: Identifiable, Equatable {
    var id = UUID()
    var title: String
    var message: String
}

/// A short-lived confirmation shown as a toast.
///
/// The identity matters as much as the text: the toast's auto-dismiss is driven
/// by a `.task(id:)`, which only restarts when the id *changes*. A plain
/// `String?` therefore broke in a very visible way — importing the same number
/// of songs twice produced an identical string, the id never changed, the
/// dismiss task never restarted, and the old toast stayed on screen forever.
/// A fresh `id` per notice guarantees every notice gets its own timer, and
/// `token` lets the view tell a genuine repeat apart from a redraw.
struct NoticeMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    /// Incremented per notice so a repeated message still counts as new.
    let token: Int
}
