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
            return "随机播放"
        case .stableRandom:
            return "固定随机"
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
