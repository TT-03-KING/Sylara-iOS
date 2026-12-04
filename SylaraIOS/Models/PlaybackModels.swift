import Foundation

enum PlaybackMode: String, Codable, CaseIterable, Identifiable {
    case sequential
    /// The one random mode: the queue is shuffled once and then walked in that
    /// order, so "what plays next" has a stable, showable answer.
    ///
    /// The raw value stays `stableRandom` on purpose — that is what every
    /// install has on disk, and renaming it would silently reset the preference
    /// of anyone who had picked 固定随机. The retired 真随机 ("trueRandom") has no
    /// case any more; `stored(_:)` maps it onto this one.
    case random = "stableRandom"
    /// 心动模式：围绕正在播的在线歌曲，把相似歌曲随机插进队列中段（不是队尾
    /// 补充）。对本地队列不生效——本地歌保持原顺序播放。
    case heartFeel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sequential:
            return "顺序播放"
        case .random:
            return "随机播放"
        case .heartFeel:
            return "心动模式"
        }
    }

    var icon: String {
        switch self {
        case .sequential:
            return "arrow.right"
        case .random:
            return "shuffle"
        case .heartFeel:
            return "heart.fill"
        }
    }

    /// Resolves a value read from storage or from an exported settings file.
    ///
    /// Two older values exist in the wild: `"stableRandom"` (still this case's
    /// raw value) and `"trueRandom"`, a mode that no longer exists. Mapping the
    /// latter instead of dropping it keeps an upgrading user in a random mode
    /// rather than quietly switching them to sequential.
    static func stored(_ raw: String?) -> PlaybackMode {
        guard let raw, !raw.isEmpty else { return .random }
        if raw == "trueRandom" { return .random }
        return PlaybackMode(rawValue: raw) ?? .random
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
