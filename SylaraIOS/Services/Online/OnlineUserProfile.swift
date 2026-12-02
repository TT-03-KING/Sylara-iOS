import Foundation

// MARK: - 个人主页
//
// Shapes mirror `v1/user/detail/{uid}` and the follow/fan list routes. The
// detail endpoint answers a rich payload; only the fields the profile screen
// shows are kept.

/// What the profile screen needs about one user.
struct OnlineUserProfile: Equatable {
    let userID: Int64
    let nickname: String
    let avatarURL: String?
    let signature: String?
    /// 网易云等级 (0–10).
    let level: Int?
    /// 累计听歌数.
    let listenSongs: Int?
    let followsCount: Int?
    let followersCount: Int?
    let playlistCount: Int?
}

struct OnlineUserSummary: Identifiable, Equatable {
    let userID: Int64
    let nickname: String
    let avatarURL: String?
    let signature: String?

    var id: Int64 { userID }
}

extension NeteaseMusicProvider {
    /// `v1/user/detail/{uid}` — level, listen stats, follow counts.
    func userDetail(userID: Int64) async throws -> OnlineUserProfile {
        let data = try await weapiData("w/v1/user/detail/\(userID)", body: [:])
        let response = try decode(UserDetailResponse.self, from: data)
        guard let profile = response.profile else { throw OnlineMusicError.malformedResponse }
        return OnlineUserProfile(
            userID: profile.userId ?? userID,
            nickname: profile.nickname ?? "",
            avatarURL: profile.avatarUrl,
            signature: profile.signature,
            level: response.level,
            listenSongs: response.listenSongs,
            followsCount: profile.follows,
            followersCount: profile.followeds,
            playlistCount: profile.playlistCount
        )
    }

    private struct UserDetailResponse: Decodable {
        struct Profile: Decodable {
            let userId: Int64?
            let nickname: String?
            let avatarUrl: String?
            let signature: String?
            let follows: Int?
            let followeds: Int?
            let playlistCount: Int?
        }

        let level: Int?
        let listenSongs: Int?
        let profile: Profile?
    }

    /// Accounts the user follows. Cursor via `limit`/`offset`, same as the
    /// desktop client.
    func follows(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineUserSummary] {
        try await followList(path: "user/get/follows", userID: userID, limit: limit, offset: offset)
    }

    /// Accounts following the user.
    func followers(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineUserSummary] {
        try await followList(path: "user/get/followers", userID: userID, limit: limit, offset: offset)
    }

    private func followList(path: String, userID: Int64, limit: Int, offset: Int) async throws -> [OnlineUserSummary] {
        let body: [String: Any] = [
            // The relationship routes disagree on the parameter name across
            // builds (`uid` vs `userId`); sending both is harmless and avoids a
            // "code 400" that reads as a load failure.
            "uid": userID,
            "userId": userID,
            "limit": limit,
            "offset": offset,
            // The web client always sends `order`; some mirror builds reject
            // the route without it.
            "order": true
        ]
        // Mirrors differ on whether these relationship routes need the `w/`
        // prefix (the account route does). Try the plain form, then the
        // prefixed one, and only then surface the original error.
        let data: Data
        do {
            data = try await weapiData(path, body: body)
        } catch {
            AppLog.log("Follow list \(path) failed, retrying with w/ prefix: \(error.localizedDescription)")
            data = try await weapiData("w/\(path)", body: body)
        }
        let response = try decode(FollowListResponse.self, from: data)
        // `(response.follow ?? [])` rather than `response.follow.map`: the
        // optional's `map` also resolves against SwiftUI's `Optional: Gesture`
        // overload in some compilation batches, and the wrong pick fails to
        // compile. Coalescing first pins the stdlib meaning.
        let items = response.follow ?? []
        return items.map {
            OnlineUserSummary(
                userID: $0.userId ?? 0,
                nickname: $0.nickname ?? "",
                avatarURL: $0.avatarUrl,
                signature: $0.signature
            )
        }
    }

    private struct FollowListResponse: Decodable {
        struct Item: Decodable {
            let userId: Int64?
            let nickname: String?
            let avatarUrl: String?
            let signature: String?
        }

        let follow: [Item]?
    }

    /// Follows or unfollows a user.
    ///
    /// Web API, not eapi — the desktop build has seen eapi reject *artist*
    /// subscriptions with -460, and user follows run through the same
    /// relationship routes, so the web profile is used defensively here too.
    func followUser(userID: Int64, follow: Bool) async throws {
        _ = try await weapiData("user/follow/\(userID)", body: ["t": follow ? "1" : "0"])
    }
}

extension OnlineMusicService {
    /// The signed-in content account's own profile, for the settings header
    /// and the profile screen. Cached by `refreshAccount` on the session; the
    /// profile screen re-fetches counts, which change constantly.
    func currentUserDetail() async throws -> OnlineUserProfile {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        let userID = session.contentAccount?.userID ?? account?.userID ?? 0
        guard userID > 0 else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.userDetail(userID: userID)
    }

    /// Any user's profile — used by the profile screen for comment authors and
    /// follow-list rows, not just the signed-in account.
    func userDetail(userID: Int64) async throws -> OnlineUserProfile {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        guard userID > 0 else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.userDetail(userID: userID)
    }

    /// A user's playlists (created and collected), for the profile screen.
    func playlists(userID: Int64) async throws -> [NeteasePlaylist] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.userPlaylists(userID: userID)
    }

    func follows(userID: Int64, offset: Int) async throws -> [OnlineUserSummary] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.follows(userID: userID, limit: 30, offset: offset)
    }

    func followers(userID: Int64, offset: Int) async throws -> [OnlineUserSummary] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.followers(userID: userID, limit: 30, offset: offset)
    }

    func followUser(_ follow: Bool, userID: Int64) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.followUser(userID: userID, follow: follow)
    }
}
