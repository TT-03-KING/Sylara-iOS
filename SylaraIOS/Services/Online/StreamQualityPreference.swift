import Foundation

/// 在线取流的期望音质上限。
///
/// 列表即阶梯：`resolveStream` 从高档往低档问，服务端只发到账号够得着的那一档。
/// 蜂窝网络默认取 `exhigh`，避免 Hi-Res FLAC 在慢网下长时间缓冲。
enum StreamQualityPreference: String, CaseIterable, Identifiable, Hashable {
    case hires
    case lossless
    case exhigh
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hires: return "Hi-Res"
        case .lossless: return "无损"
        case .exhigh: return "较高"
        case .standard: return "标准"
        }
    }

    /// 请求音质时写在 `encodeType` 里的值。低档直接要 MP3，起播更快。
    var encodeType: String {
        switch self {
        case .hires, .lossless: return "flac"
        case .exhigh, .standard: return "mp3"
        }
    }

    /// 从这一档开始往下的完整请求阶梯。
    var levels: [String] {
        switch self {
        case .hires: return ["hires", "lossless", "exhigh", "standard"]
        case .lossless: return ["lossless", "exhigh", "standard"]
        case .exhigh: return ["exhigh", "standard"]
        case .standard: return ["standard"]
        }
    }

    /// 缓冲超时时降一档。已经是最低档则返回 nil。
    var lowered: StreamQualityPreference? {
        switch self {
        case .hires: return .lossless
        case .lossless: return .exhigh
        case .exhigh: return .standard
        case .standard: return nil
        }
    }

    static func stored(_ raw: String?) -> StreamQualityPreference {
        raw.flatMap(StreamQualityPreference.init(rawValue:)) ?? .hires
    }
}
