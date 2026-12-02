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
    /// Whether the signed-in account already follows this user, when the
    /// endpoint says so.
    var followed: Bool? = nil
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
    ///
    /// weapi 路径是 `/weapi/v1/user/detail/{id}`；之前写成 `w/v1/...`，那个路径
    /// 不存在，整个主页（等级/听歌/关注/粉丝的真实数字）一直是"加载失败"。
    /// weapi 被拒时退回老的无签名 GET（和关注列表同一套路）。
    func userDetail(userID: Int64) async throws -> OnlineUserProfile {
        do {
            let data = try await weapiData("v1/user/detail/\(userID)", body: [:])
            return try userProfile(from: data, fallbackID: userID)
        } catch {
            AppLog.log("weapi user/detail failed (\(error.localizedDescription)); trying legacy api route")
        }
        guard let url = URL(string: "\(baseURL.absoluteString)/api/v1/user/detail/\(userID)") else {
            throw OnlineMusicError.notConfigured
        }
        let data = try await http.data(for: url, headers: headers)
        return try userProfile(from: data, fallbackID: userID)
    }

    private func userProfile(from data: Data, fallbackID: Int64) throws -> OnlineUserProfile {
        let response = try JSONDecoder().decode(UserDetailResponse.self, from: data)
        guard let profile = response.profile else { throw OnlineMusicError.malformedResponse }
        return OnlineUserProfile(
            userID: profile.userId ?? fallbackID,
            nickname: profile.nickname ?? "",
            avatarURL: profile.avatarUrl,
            signature: profile.signature,
            level: response.level,
            listenSongs: response.listenSongs,
            followsCount: profile.follows,
            followersCount: profile.followeds,
            playlistCount: profile.playlistCount,
            followed: profile.followed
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
            let followed: Bool?
        }

        let level: Int?
        let listenSongs: Int?
        let profile: Profile?
    }

    /// Accounts the user follows.
    ///
    /// The real route is `weapi/user/getfollows` (no slash between get and
    /// follows) — the slash-separated form used earlier does not exist, which is
    /// what made the list "拒绝请求".
    func follows(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineUserSummary] {
        try await followList(path: "user/getfollows", userID: userID, limit: limit, offset: offset, payloadKey: "follow")
    }

    /// Accounts following the user (`weapi/user/getfolloweds`).
    func followers(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineUserSummary] {
        try await followList(path: "user/getfolloweds", userID: userID, limit: limit, offset: offset, payloadKey: "followeds")
    }

    private func followList(
        path: String,
        userID: Int64,
        limit: Int,
        offset: Int,
        payloadKey: String
    ) async throws -> [OnlineUserSummary] {
        // The body key is `userId` (not `uid`) on both routes; `order` is what
        // the web client sends for the follows list.
        let body: [String: Any] = [
            "userId": userID,
            "uid": userID,
            "limit": limit,
            "offset": offset,
            "order": true,
            "csrf_token": ""
        ]
        do {
            let data = try await weapiData(path, body: body)
            return try decodeFollowList(data, payloadKey: payloadKey)
        } catch {
            AppLog.log("weapi \(path) failed (\(error.localizedDescription)); trying legacy api route")
        }
        // Legacy unsigned route: `/api/user/getfolloweds/{uid}` is what the
        // mobile web fallback uses and needs no signature, only the cookie.
        let legacyPath = "api/\(path)/\(userID)?offset=\(offset)&limit=\(limit)"
        guard let url = URL(string: "\(baseURL.absoluteString)/\(legacyPath)") else {
            throw OnlineMusicError.notConfigured
        }
        let data = try await http.data(for: url, headers: headers)
        return try decodeFollowList(data, payloadKey: payloadKey)
    }

    private func decodeFollowList(_ data: Data, payloadKey: String) throws -> [OnlineUserSummary] {
        let raw = try decode(FollowListEnvelope.self, from: data)
        let items = payloadKey == "followeds"
            ? (raw.followeds ?? raw.follow ?? [])
            : (raw.follow ?? raw.followeds ?? [])
        return items.map {
            OnlineUserSummary(
                userID: $0.userId ?? 0,
                nickname: $0.nickname ?? "",
                avatarURL: $0.avatarUrl,
                signature: $0.signature
            )
        }
    }

    private struct FollowListEnvelope: Decodable {
        struct Item: Decodable {
            let userId: Int64?
            let nickname: String?
            let avatarUrl: String?
            let signature: String?
        }

        let follow: [Item]?
        let followeds: [Item]?
    }

    /// Follows or unfollows a user.
    ///
    /// Several path shapes have shipped for this verb over the years; they are
    /// tried in order and the first accepted answer wins, because a rejected
    /// first guess is indistinguishable in the UI from the feature not existing.
    func followUser(userID: Int64, follow: Bool) async throws {
        let value = follow ? "1" : "0"
        let attempts: [(String, [String: Any])] = [
            ("user/follow/\(userID)", ["t": value]),
            ("follow/\(userID)", ["t": value]),
            ("user/follow", ["id": userID, "t": value]),
            ("user/disfollow/\(userID)", [:])
        ]
        var lastError: Error?
        for (path, body) in attempts {
            do {
                _ = try await weapiData(path, body: body)
                return
            } catch {
                lastError = error
                AppLog.log("Follow route \(path) failed: \(error.localizedDescription)")
            }
        }
        // Legacy unsigned route, the same family the follow lists fall back to.
        if let url = URL(string: "\(baseURL.absoluteString)/api/user/follow/\(userID)") {
            do {
                _ = try await http.post(form: ["t": value], to: url, headers: headers)
                return
            } catch {
                lastError = error
                AppLog.log("Follow legacy route failed: \(error.localizedDescription)")
            }
        }
        throw lastError ?? OnlineMusicError.providerRejected(-1)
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
