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
    /// 这条路由的入口是 `/api/v1/user/detail/{uid}` + weapi 加密体，而不是
    /// `/weapi/v1/user/detail/{uid}`（后者实测 404/405，日志里连续八次失败，
    /// 私信列表的昵称和头像因此全空）。依次尝试三种已验证过的客户端形式，
    /// 任一成功即返回；全部失败才把最后一个错误抛给界面。
    func userDetail(userID: Int64) async throws -> OnlineUserProfile {
        var lastError: Error?

        // 1) Web 客户端主流形式：/api + weapi 签名体。
        do {
            let data = try await weapiAPIData("v1/user/detail/\(userID)", body: [:])
            return try userProfile(from: data, fallbackID: userID)
        } catch {
            lastError = error
            AppLog.log("userDetail /api weapi failed (\(error.localizedDescription)); trying eapi")
        }

        // 2) 移动端 fallback：`/w/v1/user/detail/{uid}` + eapi 签名，带 all/userId。
        do {
            let data = try await eapiData(
                "/api/w/v1/user/detail/\(userID)",
                body: ["all": "true", "userId": userID]
            )
            return try userProfile(from: data, fallbackID: userID)
        } catch {
            lastError = error
            AppLog.log("userDetail eapi failed (\(error.localizedDescription)); trying legacy GET")
        }

        // 3) 老的无签名 GET，只靠 Cookie（关注列表同套路）。
        guard let url = URL(string: "\(baseURL.absoluteString)/api/v1/user/detail/\(userID)") else {
            throw OnlineMusicError.notConfigured
        }
        do {
            let data = try await http.data(for: url, headers: headers)
            return try userProfile(from: data, fallbackID: userID)
        } catch {
            lastError = error
            AppLog.log("userDetail legacy GET failed (\(error.localizedDescription))")
        }
        throw lastError ?? OnlineMusicError.malformedResponse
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

/// A fetched profile plus when it was fetched, so the cache can expire it.
/// A named struct rather than a tuple: tuple-valued dictionaries and the
/// member access on them are a needless tax on the type checker.
struct CachedUserDetail {
    let profile: OnlineUserProfile
    let fetchedAt: Date
}

/// How long a fetched profile's stats stay fresh when re-entering the profile
/// screen. Outside the `@Observable` class so it needs no wrapper attribute.
private let userDetailTTL: TimeInterval = 5 * 60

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

    /// 个人主页入口：短时缓存统计数字。
    ///
    /// 只在拿到「有内容」的 profile 时缓存——失败或从账号信息拼出来的空壳
    /// （level/listenSongs 为 nil）不能存，否则会把加载失败固化五分钟。
    /// 下拉刷新走 `userDetail` 原路绕过缓存，用户仍可强制更新。
    func cachedUserDetail(userID: Int64) async throws -> OnlineUserProfile {
        let now = Date()
        if let hit = userDetailCache[userID] {
            let age = now.timeIntervalSince(hit.fetchedAt)
            if age < userDetailTTL {
                return hit.profile
            }
        }
        let detail = try await userDetail(userID: userID)
        if detail.level != nil || detail.listenSongs != nil || detail.followersCount != nil {
            userDetailCache[userID] = CachedUserDetail(profile: detail, fetchedAt: now)
        }
        return detail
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
