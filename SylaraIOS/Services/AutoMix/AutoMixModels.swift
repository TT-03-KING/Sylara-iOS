import Foundation

enum AutoMixMode: String, CaseIterable, Identifiable, Hashable {
    case off
    case fixed
    case smart

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .fixed: return "固定交叉淡化"
        case .smart: return "智能混音"
        }
    }

    var detail: String {
        switch self {
        case .off: return "按原样切歌"
        case .fixed: return "按设定时长重叠前后两首"
        case .smart: return "分析节拍、能量与开头静音，自动选择衔接点"
        }
    }
}

enum AutoMixFadeCurve: String, CaseIterable, Identifiable, Hashable {
    case equalPower
    case smooth
    case linear

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equalPower: return "等功率"
        case .smooth: return "平滑"
        case .linear: return "线性"
        }
    }

    /// 旧曲在 progress（0→1）时的音量。
    func outgoingVolume(_ progress: Double) -> Float {
        let p = min(1, max(0, progress))
        switch self {
        case .linear:
            return Float(1 - p)
        case .equalPower:
            return Float(cos(p * .pi / 2))
        case .smooth:
            let t = p * p * (3 - 2 * p)
            return Float(1 - t)
        }
    }

    /// 新曲在 progress（0→1）时的音量。
    func incomingVolume(_ progress: Double) -> Float {
        let p = min(1, max(0, progress))
        switch self {
        case .linear:
            return Float(p)
        case .equalPower:
            return Float(sin(p * .pi / 2))
        case .smooth:
            return Float(p * p * (3 - 2 * p))
        }
    }
}

struct AutoMixConfiguration: Equatable, Sendable {
    var mode: AutoMixMode
    var transitionDuration: TimeInterval
    var fadeCurve: AutoMixFadeCurve
    var tailCutSeconds: TimeInterval
    var skipQuietOpening: Bool
    var tempoMatching: Bool
    var maxTempoAdjustPercent: Double

    static let fixedFallback = AutoMixConfiguration(
        mode: .fixed,
        transitionDuration: 4,
        fadeCurve: .equalPower,
        tailCutSeconds: 0,
        skipQuietOpening: false,
        tempoMatching: false,
        maxTempoAdjustPercent: 6
    )
}

struct AutoMixAnalysis: Equatable, Sendable {
    var duration: TimeInterval
    var bpm: Double?
    var quietOpening: TimeInterval
    var windowCount: Int
}

struct AutoMixPlan: Equatable, Sendable {
    /// 重叠长度（秒）。
    var transitionDuration: TimeInterval
    /// 距离旧曲自然结束还有多久开始切到下一首（含尾部裁切）。
    var outgoingLeadTime: TimeInterval
    /// 新曲从哪个位置开始播放（跳过安静开头时 > 0）。
    var incomingStartOffset: TimeInterval
    var fadeCurve: AutoMixFadeCurve
    /// 新曲播放速率（变速匹配后）。
    var incomingRate: Double
    var isSmart: Bool
}
