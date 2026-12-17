import Foundation

/// One result row from an online provider.
///
/// A value type on purpose. Search results are transient: they live in the
/// search screen only, and the few a user keeps are copied into a `Song` row.
/// Keeping them out of SwiftData means a search that returns 30 hits does not
/// touch the library database at all.

/// 一位歌手（搜索卡片与歌手主页共用）。
struct OnlineArtist: Identifiable, Hashable, Sendable {
    let providerID: String
    let externalID: String
    var name: String
    /// 头像（已规范化为 https）。搜索接口只给 picUrl，详情接口给 img1v1Url。
    var avatarURL: URL?

    var id: String { "\(providerID):\(externalID)" }
}

/// 歌手主页的数据：基本信息、简介与热门歌曲。
struct OnlineArtistPage: Sendable {
    let artist: OnlineArtist
    var brief: String?
    var songCount: Int?
    var albumCount: Int?
    let songs: [OnlineTrack]
}

struct OnlineTrack: Identifiable, Hashable, Sendable {
    /// Which provider produced this row ("netease"). Stored with the song so a
    /// later playback knows where to ask for a stream.
    let providerID: String
    /// The provider's own id for the track. Together with `providerID` this is
    /// what makes a song identifiable across syncs — the title/artist pair is
    /// not, because tags differ between the provider and the local file.
    let externalID: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    /// Already normalised to https by the provider. `nil` when the provider
    /// returned no cover.
    var artworkURL: URL?

    var id: String { "\(providerID):\(externalID)" }

    var displayArtist: String {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知歌手" : trimmed
    }

    var displayAlbum: String {
        let trimmed = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知专辑" : trimmed
    }

    var durationText: String {
        guard duration.isFinite, duration > 0 else { return "--:--" }
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// One page of search results.
struct OnlineSearchPage: Sendable {
    var tracks: [OnlineTrack]
    /// Whether the provider believes there are more results behind this page.
    var hasMore: Bool
}

/// Lyrics as the provider returns them: an LRC body plus an optional
/// translation body, both still unparsed.
///
/// Kept as raw text because the existing `LyricsParser` already understands
/// every dialect that matters here — line-timed LRC, karaoke multi-timestamp
/// lines, word-level timing and paired translation lines.
struct OnlineLyricsPayload: Sendable {
    var lrc: String?
    var translation: String?

    var isEmpty: Bool {
        (lrc?.isEmpty ?? true) && (translation?.isEmpty ?? true)
    }
}

enum OnlineMusicError: LocalizedError {
    case notConfigured
    case badResponse(Int)
    case serviceUnavailable
    case noStream
    case malformedResponse
    /// The provider answered 301: the cookie is missing or expired.
    case notLoggedIn
    /// The track needs an active membership and no signed-in account had one.
    ///
    /// Distinguished from `noStream` because the user can act on it: it points
    /// at the account settings, not at the song.
    case membershipRequired
    /// A paid album (`fee = 4`). No membership tier covers it, so telling the
    /// user to check their membership would send them the wrong way.
    case purchaseRequired
    /// The provider answered -460: the signed request was rejected.
    ///
    /// This is the one failure that looks identical to every other from the
    /// outside — the body simply carries a code. Naming it makes the difference
    /// between "sign in again" and "the request signing is wrong" visible in the
    /// self check.
    case encryptionRejected
    /// Any other non-200 code the provider returned.
    case providerRejected(Int)
    /// A new playlist was submitted without a name.
    case emptyPlaylistName

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没有配置在线音源地址，请到设置里填写。"
        case .badResponse:
            // The status code goes to the log and the self-check report; on screen
            // it is noise the user cannot act on.
            return "在线音源暂时不可用，请稍后再试。如果一直这样，检查一下音源地址。"
        case .serviceUnavailable:
            return "无法连接在线音源，请检查网络后重试。"
        case .noStream:
            return "这首歌仅限会员播放，或暂时没有可用音源（可能已下架或受版权限制）。"
        case .malformedResponse:
            return "在线音源的返回内容无法解析，接口格式可能已经变了。"
        case .notLoggedIn:
            return "登录状态已失效，请到「设置 › 在线音乐」重新登录。"
        case .membershipRequired:
            return "这首歌需要会员才能播放。如果已经指定了会员账号，可能是它的登录状态已失效。"
        case .purchaseRequired:
            return "这首歌属于付费数字专辑，需要单独购买后才能播放，会员也不包含。"
        case .encryptionRejected:
            return "音源拒绝了这次请求，可能需要重新登录，或这个地区用不了。"
        case .providerRejected:
            return "音源拒绝了这次请求，稍后再试或重新登录。"
        case .emptyPlaylistName:
            return "歌单需要一个名字。"
        }
    }
}

/// Paid membership tier on the provider.
///
/// `Codable` because an account record persists it alongside the membership
/// expiry — a stored tier with no date could only ever be stale.
enum NeteaseVipLevel: String, Sendable, Codable {
    case none
    case vip
    case svip

    var label: String? {
        switch self {
        case .none: return nil
        case .vip: return "VIP"
        case .svip: return "SVIP"
        }
    }

    /// Whether the tier is a paid one at all. Expiry is checked separately —
    /// this only answers "is this a membership tier", not "is it still valid".
    var isPaid: Bool { self != .none }

    /// Ordering, for "which signed-in account has the best membership".
    ///
    /// `rawValue` would sort alphabetically (`none` < `svip` < `vip`), which is
    /// exactly backwards for the one place this is used.
    var rank: Int {
        switch self {
        case .none: return 0
        case .vip: return 1
        case .svip: return 2
        }
    }
}

/// The signed-in account, as the provider describes it.
struct NeteaseAccount: Sendable, Equatable {
    var userID: Int64
    var nickname: String
    var avatarURL: URL?
    var vipLevel: NeteaseVipLevel = .none

    var displayName: String {
        nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "网易云用户" : nickname
    }
}

/// A playlist on the provider's side.
///
/// Not to be confused with the app's own `Playlist` model: this one lives on the
/// account, is read-only here, and its tracks are streamed rather than stored.
struct NeteasePlaylist: Identifiable, Sendable, Equatable, Hashable {
    let id: String
    var name: String
    var coverURL: URL?
    var trackCount: Int
    var creatorID: Int64
    var isOwned: Bool
    /// The server's own classification. 5 is 我喜欢的音乐.
    var specialType: Int? = nil
    /// Whether the signed-in account has collected this playlist. Nil when the
    /// route did not say (it is only reported for somebody else's playlists).
    var isSubscribed: Bool? = nil

    var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名歌单" : name
    }

    /// 我喜欢的音乐 behaves differently from every other playlist: it cannot be
    /// written to through the ordinary track route, only through the like call,
    /// and it cannot be deleted or renamed at all.
    var isLikedSongs: Bool { specialType == 5 }

    /// Whether tracks can be added or removed one by one. A collected playlist
    /// belongs to someone else; the liked list has its own route.
    var supportsTrackEditing: Bool { isOwned && !isLikedSongs }
}
