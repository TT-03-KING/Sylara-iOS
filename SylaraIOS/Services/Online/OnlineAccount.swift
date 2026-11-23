import Foundation

/// One signed-in provider account, as the app remembers it.
///
/// The app used to hold a single `MUSIC_U` cookie, which made "whose account is
/// this?" and "whose entitlement is this?" the same question. They are not:
/// the shelves the user browses (playlists, daily picks, likes) belong to a
/// content account, while the right to stream a members-only track belongs to
/// whichever account holds the membership. This record is the unit both roles
/// point at.
///
/// The cookie itself is **not** a field. Only the keychain slot is, because
/// `Codable` here means "written into UserDefaults", and a bearer credential in
/// a plain defaults file is readable from an app-container backup.
struct OnlineAccount: Codable, Identifiable, Sendable, Equatable {
    /// Local identity, stable from the moment the account is added.
    ///
    /// Deliberately not the provider's `userID`: the uid is only known after a
    /// profile request succeeds, and a record without a usable id would have
    /// nothing to point at while that request is in flight. The uid is metadata.
    let slot: UUID
    var userID: Int64
    var nickname: String
    var avatarURLString: String?
    var vipLevel: NeteaseVipLevel
    /// `musicPackage.expireTime` / `associator.expireTime`, resolved to a date.
    /// `nil` when the endpoint returned no expiry at all.
    var vipExpiresAt: Date?
    var credential: OnlineCredentialState
    var lastVerifiedAt: Date?
    var addedAt: Date

    var id: UUID { slot }

    var displayName: String {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return userID > 0 ? "账号 \(userID)" : "未识别账号"
    }

    /// Whether the membership is paid **right now**.
    ///
    /// `vipLevel` is only as fresh as the last profile fetch, and a membership
    /// that lapsed this morning still reads `vip` in the stored record. The
    /// stored expiry is what settles it locally, without a round trip: a date in
    /// the past is proof the entitlement is gone. A missing expiry (some SVIP
    /// shapes omit it) falls back to the level flag rather than guessing.
    var isMemberEntitled: Bool {
        guard vipLevel != .none else { return false }
        guard let vipExpiresAt else { return true }
        return vipExpiresAt > Date()
    }

    /// Human-readable membership state for the account list.
    var membershipSummary: String {
        guard let vipExpiresAt else { return vipLevel.label ?? "非会员" }
        guard vipExpiresAt > Date() else {
            return "\(vipLevel.label ?? "会员")已过期（\(Self.dayFormatter.string(from: vipExpiresAt))）"
        }
        return "\(vipLevel.label ?? "会员") · 至 \(Self.dayFormatter.string(from: vipExpiresAt))"
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy.MM.dd"
        return formatter
    }()
}

/// Whether the stored cookie is still believed to work.
///
/// Only `expired` changes behaviour: an account in that state is skipped as a
/// streaming candidate until it is re-authenticated, so a dead member cookie
/// costs one rejected request, not one per song.
enum OnlineCredentialState: String, Codable, Sendable {
    case unknown
    case valid
    case expired
}

/// The two hats an account can wear.
///
/// One account may hold both. Keeping them as separate roles rather than a
/// single "current account" is what lets a non-member account supply the
/// content while a member account supplies the privilege.
enum OnlineAccountRole: String, Codable, Sendable, CaseIterable, Identifiable {
    case content
    case playback

    var id: String { rawValue }

    var title: String {
        switch self {
        case .content: return "内容账号"
        case .playback: return "播放权益账号"
        }
    }

    var explanation: String {
        switch self {
        case .content: return "歌单、每日推荐、收藏和喜欢都来自这个账号。所有写入也落在它身上。"
        case .playback: return "只用于播放取流。播放时优先用它的会员权限，不读取它的推荐和歌单。"
        }
    }
}

/// Which account a single request is made as.
///
/// Every call site has to name one. That is the whole design: ambiguity here is
/// what produced "liking a song silently liked it on the wrong account", so the
/// choice is explicit rather than read from a mutable "current account".
enum OnlineRequestIdentity: Sendable, Equatable {
    case content
    case playback
    case anonymous
}

/// Where the URL that is about to play came from.
enum PlaybackSource: Sendable, Equatable {
    case memberAccount(String)
    case contentAccount(String)
    case anonymous

    var label: String {
        switch self {
        case .memberAccount(let name): return "权益账号 · \(name)"
        case .contentAccount(let name): return "内容账号 · \(name)"
        case .anonymous: return "未登录"
        }
    }
}

/// A playable URL plus what it actually grants.
///
/// `isPreview` is the point of this type. The provider happily answers with a
/// URL for a members-only song on a free account — it is a 30-second clip. A
/// resolver that only checks "did I get a URL?" therefore reports success and
/// the player starts a trial the user did not ask for.
struct StreamResolution: Sendable {
    var url: URL
    var isPreview: Bool
    var previewSeconds: Int?
    var quality: String
}

/// Why an account cannot stream a track at all.
enum StreamRestriction: Sendable, Equatable {
    /// The account needs an active membership — not fixable by falling back.
    case membershipRequired
    /// Paid album (`fee = 4`): no membership tier covers it.
    case purchaseRequired
    /// Delisted, region-blocked, or no copyright.
    case unavailable
}

/// One account's answer to "can you play this?".
///
/// Both fields `nil` means "no usable answer" — a rejected signed request, a
/// body that changed shape, a URL-less payload with no classification. The
/// caller is expected to try the next identity; treating it as a hard failure
/// is how a stale member cookie would block the account that can still play.
struct StreamAttempt: Sendable {
    var resolution: StreamResolution?
    var restriction: StreamRestriction?
}

/// A resolved playback, ready for the player.
struct PlaybackResolution: Sendable {
    var url: URL
    var isPreview: Bool
    var previewSeconds: Int?
    var source: PlaybackSource
    /// Set when the playback account had to be bypassed, so the player can say
    /// why the quality dropped instead of leaving the user guessing.
    var note: String?
    /// The quality the platform actually served (hires / lossless / exhigh /
    /// standard / outer). Nil for sources that have no quality concept.
    var quality: String? = nil
}
