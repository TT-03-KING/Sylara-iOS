import CryptoKit
import Foundation

/// 网易云音乐适配器。
///
/// 账号、歌单、歌词与取流都走 weapi（`NeteaseCrypto` 做 AES-128-CBC + RSA
/// 签名），取流按音质阶梯申请 `song/enhance/player/url/v1`（hires → lossless
/// → exhigh），会员账号可拿到无损/Hi-Res；未登录时回退明文直链
/// `GET /song/media/outer/url`（最高 128K MP3）。
///
/// - 搜索  `GET /api/search/get`
/// - 歌词  `GET /api/song/lyric`
/// - 直链  `GET /song/media/outer/url`（匿名兜底）
struct NeteaseMusicProvider: OnlineMusicProvider {
    let baseURL: URL
    /// The signed-in cookie header, empty when anonymous.
    ///
    /// Anonymous search works, but the platform answers a narrower result set
    /// and refuses anything that needs an account. Passed in per request rather
    /// than read from a global so a signed-out state cannot leak a stale value.
    let cookie: String
    /// 当前网络下的音质上限。低档直接走 MP3，避免慢网缓冲。
    let streamQuality: StreamQualityPreference
    /// Internal so the Online/* extension files can reach the legacy unsigned
    /// routes (`/api/...`) that need no signing.
    let http: OnlineHTTPClient

    init(
        baseURL: URL,
        cookie: String = "",
        streamQuality: StreamQualityPreference = .hires,
        http: OnlineHTTPClient = OnlineHTTPClient()
    ) {
        // Normalised once here: the stream URL is built by string concatenation
        // below, and a base ending in "/" would produce "//song/..." — which the
        // server answers with a 404 rather than a redirect.
        let raw = baseURL.absoluteString
        let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        self.baseURL = URL(string: trimmed) ?? baseURL
        self.cookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        self.streamQuality = streamQuality
        self.http = http
    }

    var id: String { "netease" }
    var displayName: String { "网易云音乐" }

    /// The site expects a browser-ish request. Without a referer and a cookie
    /// the search endpoint answers with an empty result rather than an error,
    /// which is indistinguishable from "no matches" to the caller.
    var headers: [String: String] {
        // The anonymous fields and the session fields are one header: sending
        // two `Cookie` headers gets only one of them through.
        let anonymous = "os=ios; appver=8.10.90; osver=17.0"
        let combined = cookie.isEmpty ? anonymous : anonymous + "; " + cookie
        return [
            "Referer": "https://music.163.com/",
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Cookie": combined
        ]
    }

    // MARK: - 搜索

    func search(query: String, limit: Int, offset: Int) async throws -> OnlineSearchPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OnlineSearchPage(tracks: [], hasMore: false)
        }
        let cappedLimit = min(max(limit, 1), 50)
        let safeOffset = max(offset, 0)

        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/search/get"),
            resolvingAgainstBaseURL: false
        ) else {
            throw OnlineMusicError.notConfigured
        }
        components.queryItems = [
            URLQueryItem(name: "s", value: trimmed),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: String(cappedLimit)),
            URLQueryItem(name: "offset", value: String(safeOffset))
        ]
        guard let url = components.url else {
            throw OnlineMusicError.notConfigured
        }

        let response = try await http.decode(SearchResponse.self, from: url, headers: headers)
        guard let result = response.result else {
            // A 200 with no `result` is what the endpoint returns when it wants
            // a cookie it did not get; reporting it as "no matches" would hide
            // a broken source behind an empty list.
            throw OnlineMusicError.malformedResponse
        }
        let rawSongs = result.songs ?? []
        let tracks = await fillingMissingArtwork(in: rawSongs.compactMap(track(from:)))
        let total = result.songCount ?? tracks.count
        return OnlineSearchPage(
            tracks: tracks,
            hasMore: safeOffset + rawSongs.count < total
        )
    }

    /// Fills in cover art for a page of search results.
    ///
    /// The plain search route does not return `album.picUrl` — only the song id,
    /// title, artists and duration. That is why rows from search show no cover
    /// while rows from the daily-recommendation route (which includes `al`) do.
    /// One detail request covers the whole page, which is exactly what the
    /// desktop build's `enrichItems` does.
    ///
    /// A failure here is not fatal: the page is returned without covers rather
    /// than failing a search that otherwise succeeded.
    private func fillingMissingArtwork(in tracks: [OnlineTrack]) async -> [OnlineTrack] {
        let missing = tracks.filter { $0.artworkURL == nil }
        guard !missing.isEmpty else { return tracks }
        let ids = missing.compactMap { Int($0.externalID) }
        guard !ids.isEmpty, let details = try? await songDetails(ids: ids) else {
            return tracks
        }
        var covers: [String: URL] = [:]
        for detail in details {
            if let url = detail.artworkURL {
                covers[detail.externalID] = url
            }
        }
        guard !covers.isEmpty else { return tracks }
        return tracks.map { track in
            guard track.artworkURL == nil, let url = covers[track.externalID] else { return track }
            var filled = track
            filled.artworkURL = url
            return filled
        }
    }

    private func track(from raw: RawSong) -> OnlineTrack? {
        let externalID = String(raw.id)
        guard !externalID.isEmpty else { return nil }
        // The endpoint answers with `artists`/`album`; the newer v3 shape uses
        // `ar`/`al`. Both are read so a server-side switch does not empty the
        // artist and album columns.
        let artistNames = (raw.artists ?? raw.ar ?? []).compactMap(\.name)
        let album = raw.album ?? raw.al
        let durationMs = Double(raw.duration ?? raw.dt ?? 0)
        return OnlineTrack(
            providerID: id,
            externalID: externalID,
            title: (raw.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            artist: artistNames.joined(separator: " / "),
            album: (album?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            duration: durationMs > 0 ? durationMs / 1000 : 0,
            artworkURL: artworkURL(from: album?.picUrl)
        )
    }

    /// Covers come back as `http://p1.music.126.net/...` on older rows. ATS
    /// blocks plain http, and the host serves https, so the scheme is upgraded
    /// rather than dropped. The `param` suffix asks for a right-sized image
    /// instead of the full-size original.
    private func artworkURL(from raw: String?) -> URL? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") {
            text = "https:" + text
        }
        guard let upgraded = URL(string: text)?.upgradedToHTTPS else { return nil }
        return upgraded.appendingQuery(["param": "300y300"])
    }

    // MARK: - 歌手

    /// 相似歌曲——心动模式的曲源。`v1/discovery/simiSong` 是 weapi 老接口，
    /// 返回老字段形状（name/artists/album/duration），与搜索共用 `RawSong`
    /// 解析。id 无效时返回空数组而不是抛错：调用方（心动补队列）把空结果当
    /// "这次没有推荐"处理即可。
    func similarTracks(externalID: String, limit: Int = 30) async throws -> [OnlineTrack] {
        guard let songID = Int(externalID.trimmingCharacters(in: .whitespaces)), songID > 0 else {
            return []
        }
        let data = try await weapiData("v1/discovery/simiSong", body: [
            "songid": songID,
            "limit": limit,
            "offset": 0
        ])
        struct SimiSongPage: Decodable {
            let songs: [RawSong]?
        }
        let page = try decode(SimiSongPage.self, from: data)
        return (page.songs ?? []).compactMap { track(from: $0) }
    }

    /// 搜索歌手。搜索页顶部那张歌手卡片的来源：取第一个结果即可——搜索词
    /// 已经是用户想找的歌手名，第一个结果就是正主。
    func searchArtist(query: String) async throws -> OnlineArtist? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent("api/search/get"),
            resolvingAgainstBaseURL: false
        ) else {
            throw OnlineMusicError.notConfigured
        }
        components.queryItems = [
            URLQueryItem(name: "s", value: trimmed),
            URLQueryItem(name: "type", value: "100"),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "offset", value: "0")
        ]
        guard let url = components.url else {
            throw OnlineMusicError.notConfigured
        }
        let response = try await http.decode(ArtistSearchResponse.self, from: url, headers: headers)
        guard let raw = response.result?.artists?.first else { return nil }
        return OnlineArtist(
            providerID: id,
            externalID: String(raw.id),
            name: (raw.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            avatarURL: artworkURL(from: raw.picUrl ?? raw.img1v1Url)
        )
    }

    /// 歌手主页的一句话简介。轻请求：只取介绍，不带热门歌曲——搜索卡片上那
    /// 两行字靠它，每次搜索都拉全部热门歌曲太重。
    func artistBrief(externalID: String) async throws -> String? {
        guard let url = URL(
            string: baseURL.appendingPathComponent("api/artist/introduction/\(externalID)").absoluteString
        ) else {
            throw OnlineMusicError.notConfigured
        }
        let response = try await http.decode(ArtistIntroResponse.self, from: url, headers: headers)
        let text = response.briefDesc
            ?? response.introduction?.compactMap(\.txt).first
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 歌手主页：基本信息 + 热门歌曲。
    ///
    /// `/api/v1/artist/{id}` 一次给出头像、曲目/专辑数量和 hotSongs（约 50 首，
    /// 与官方客户端"热门歌曲"一致）；简介在另一个端点上，失败不致命——
    /// 主页宁可少一段简介也不能整页打不开。
    func artistDetail(externalID: String) async throws -> OnlineArtistPage {
        guard Int(externalID) != nil else {
            throw OnlineMusicError.malformedResponse
        }
        guard let url = URL(
            string: baseURL.appendingPathComponent("api/v1/artist/\(externalID)").absoluteString
        ) else {
            throw OnlineMusicError.notConfigured
        }
        let response = try await http.decode(ArtistDetailResponse.self, from: url, headers: headers)
        guard let rawArtist = response.artist else {
            throw OnlineMusicError.malformedResponse
        }
        let artist = OnlineArtist(
            providerID: id,
            externalID: String(rawArtist.id),
            name: (rawArtist.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            avatarURL: artworkURL(from: rawArtist.img1v1Url ?? rawArtist.picUrl)
        )
        let songs = await fillingMissingArtwork(in: (response.hotSongs ?? []).compactMap(track(from:)))
        var brief: String?
        if let introURL = URL(
            string: baseURL.appendingPathComponent("api/artist/introduction/\(externalID)").absoluteString
        ), let intro = try? await http.decode(ArtistIntroResponse.self, from: introURL, headers: headers) {
            brief = (intro.briefDesc ?? intro.introduction?.compactMap(\.txt).first)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return OnlineArtistPage(
            artist: artist,
            brief: brief,
            songCount: rawArtist.musicSize,
            albumCount: rawArtist.albumSize,
            songs: songs
        )
    }

    // MARK: - 播放地址

    func streamURL(for track: OnlineTrack) async throws -> URL {
        // One resolution path for everyone: going through the entitlement-aware
        // walk here means a caller that only wants "a URL" cannot accidentally
        // get a trial clip while believing it got the whole track. The player
        // uses `resolveStream` directly so it can *report* the difference.
        let attempt = try await resolveStream(for: track)
        if let url = attempt.resolution?.url { return url }
        if let restriction = attempt.restriction {
            switch restriction {
            case .membershipRequired: throw OnlineMusicError.membershipRequired
            case .purchaseRequired: throw OnlineMusicError.purchaseRequired
            case .unavailable: throw OnlineMusicError.noStream
            }
        }
        throw OnlineMusicError.noStream
    }

    /// The unauthenticated route: a 302 to a CDN file, no entitlement of its own.
    ///
    /// Kept separate because the resolution chain needs to fall back to it
    /// *after* trying the entitled route, without re-deriving the id checks.
    func publicStreamURL(for track: OnlineTrack) async throws -> URL {
        guard track.externalID.allSatisfy({ $0.isNumber }), !track.externalID.isEmpty else {
            throw OnlineMusicError.noStream
        }
        guard let url = URL(
            string: "\(baseURL.absoluteString)/song/media/outer/url?id=\(track.externalID).mp3"
        ) else {
            throw OnlineMusicError.noStream
        }
        // The redirect is followed here rather than by AVPlayer: see
        // `OnlineHTTPClient.resolveRedirect`. The target expires, which is why
        // this call is made on every playback and the result is never stored.
        return try await http.resolveRedirect(from: url, headers: headers)
    }

    // MARK: - 歌词

    func lyrics(for track: OnlineTrack) async throws -> OnlineLyricsPayload? {
        guard track.externalID.allSatisfy({ $0.isNumber }), !track.externalID.isEmpty else {
            return nil
        }
        guard let url = baseURL
            .appendingPathComponent("api/song/lyric")
            .appendingQuery([
                "id": track.externalID,
                "lv": "1",
                "kv": "1",
                "tv": "-1"
            ])
        else {
            return nil
        }

        let response = try await http.decode(LyricResponse.self, from: url, headers: headers)
        // `klyric` is the karaoke body with word-level timing; it is preferred
        // when present because the parser understands its per-character
        // timestamps, and it falls back to `lrc` otherwise.
        let body = response.klyric?.lyric?.nonEmpty
            ?? response.lrc?.lyric?.nonEmpty
        guard body != nil || response.tlyric?.lyric?.nonEmpty != nil else { return nil }
        return OnlineLyricsPayload(
            lrc: body,
            translation: response.tlyric?.lyric?.nonEmpty
        )
    }
}

// MARK: - 响应模型

private struct SearchResponse: Decodable {
    struct Result: Decodable {
        let songCount: Int?
        let songs: [RawSong]?
    }

    let result: Result?
}

private struct ArtistSearchResponse: Decodable {
    struct Result: Decodable { let artists: [RawArtist]? }
    let result: Result?
}

private struct RawArtist: Decodable {
    let id: Int
    let name: String?
    let picUrl: String?
    let img1v1Url: String?
}

private struct ArtistDetailResponse: Decodable {
    struct Artist: Decodable {
        let id: Int
        let name: String?
        let picUrl: String?
        let img1v1Url: String?
        let musicSize: Int?
        let albumSize: Int?
    }

    let artist: Artist?
    let hotSongs: [RawSong]?
}

private struct ArtistIntroResponse: Decodable {
    struct Section: Decodable {
        let ti: String?
        let txt: String?
    }

    let briefDesc: String?
    let introduction: [Section]?
}

/// Tolerant by design: field names differ between the two search endpoints the
/// platform serves, and a hard requirement on either shape turns a cosmetic API
/// change into "no results at all".
private struct RawSong: Decodable {
    struct Named: Decodable { let name: String? }
    struct Album: Decodable {
        let name: String?
        let picUrl: String?
    }

    let id: Int
    let name: String?
    let duration: Int?
    let dt: Int?
    let artists: [Named]?
    let ar: [Named]?
    let album: Album?
    let al: Album?
}

private struct LyricResponse: Decodable {
    struct Body: Decodable { let lyric: String? }

    let lrc: Body?
    let tlyric: Body?
    let klyric: Body?
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

// MARK: - 账号、歌单与推荐（weapi）

/// Everything below requires a signed request.
///
/// The public endpoints used by `search` and `lyrics` answer in plain form, but
/// the account routes were moved behind the platform's request signing years ago
/// and answer `-460` to anything else. `NeteaseCrypto` produces the two fields
/// those routes want; this extension only deals in paths and payloads.
extension NeteaseMusicProvider {
    /// The signed-in account, or `nil` when the cookie is missing or expired.
    func account() async throws -> NeteaseAccount? {
        try await accountProfile()?.account
    }

    /// The account plus the one fact the role assignment needs: when its paid
    /// membership runs out.
    ///
    /// `account()` alone is not enough to decide whether an account may act as
    /// the streaming account. `vipType` stays non-zero after a membership lapses
    /// and is a *growth* signal on some generations of the endpoint, so the
    /// expiry timestamp is the only value that can be trusted locally without
    /// asking again on every song.
    func accountProfile() async throws -> NeteaseAccountProfile? {
        let data = try await weapiData("w/nuser/account/get", body: [:])
        let response = try decode(AccountResponse.self, from: data)
        guard let userID = response.profile?.userId ?? response.account?.id, userID > 0 else {
            return nil
        }
        let entitlement = await vipEntitlement(
            userID: userID,
            profileType: response.profile?.vipType
        )
        return NeteaseAccountProfile(
            account: NeteaseAccount(
                userID: userID,
                nickname: response.profile?.nickname ?? "",
                avatarURL: response.profile?.avatarUrl.flatMap { URL(string: $0)?.upgradedToHTTPS },
                vipLevel: entitlement.level
            ),
            expiresAt: entitlement.expiresAt
        )
    }

    /// The account's paid tier, used for the badge next to its name.
    ///
    /// `redVipLevel` is a **growth level**, not a membership flag — ordinary
    /// accounts and lapsed members keep a non-zero value, which is why any
    /// logic based on it showed a gold badge to everybody. The actual
    /// entitlement is `musicPackage.expireTime` (or `associator.expireTime`),
    /// a millisecond timestamp: only a future one means an active membership.
    /// A past one is definitive proof the membership lapsed, even though the
    /// type fields still read non-zero.
    private func vipEntitlement(
        userID: Int64,
        profileType: Int?
    ) async -> (level: NeteaseVipLevel, expiresAt: Date?) {
        guard let data = try? await weapiData(
            "music-vip-membership/client/vip/info",
            body: ["userId": userID]
        ), let response = try? decode(VipResponse.self, from: data) else {
            return (.none, nil)
        }
        let info = response.data
        let now = Date().timeIntervalSince1970
        // Some generations of the endpoint reply with seconds instead; both
        // shapes are far apart in magnitude, so the unit is unambiguous.
        func seconds(_ raw: Double?) -> Double? {
            guard let raw, raw > 0 else { return nil }
            return raw > 1_000_000_000_000 ? raw / 1000 : raw
        }
        let expiries = [
            info?.musicPackage?.expireTime,
            info?.associator?.expireTime,
            info?.expireTime
        ].compactMap(seconds)
        // The latest of the three is the entitlement that outlives the others:
        // 音乐包 and 黑胶 are sold separately and usually end on different days.
        let latest = expiries.max().map { Date(timeIntervalSince1970: $0) }

        if !expiries.isEmpty {
            guard expiries.contains(where: { $0 > now }) else { return (.none, latest) }
        } else {
            // No expiry field at all: fall back to the account endpoint's own
            // type flag. Never to `redVipLevel`.
            guard (profileType ?? 0) > 0 else { return (.none, nil) }
        }

        if (info?.svipType ?? 0) > 0 || (profileType ?? 0) >= 11 {
            return (.svip, latest)
        }
        return (.vip, latest)
    }

    /// Playlists the account created plus the ones it collected.
    func userPlaylists(userID: Int64) async throws -> [NeteasePlaylist] {
        // NetEase caches this route server-side for a few minutes after a
        // subscribe or unsubscribe — the freshly collected playlist then only
        // shows up on the next pull minutes later. The timestamp travels twice
        // on purpose: once in the encrypted body and once in the URL, because a
        // CDN cache is keyed on the URL and cannot see the body at all. Both are
        // ignored by the handler; their only job is to make every request — and
        // every cache entry — unique.
        let data = try await weapiData(
            "user/playlist",
            body: [
                "uid": userID,
                "limit": 1000,
                "offset": 0,
                "includeVideo": true,
                "timestamp": Int(Date().timeIntervalSince1970 * 1000),
            ],
            cacheBust: true
        )
        let response = try decode(PlaylistsResponse.self, from: data)
        return (response.playlist ?? []).compactMap { item in
            guard let id = item.id else { return nil }
            let creatorID = item.creator?.userId ?? item.userId ?? 0
            return NeteasePlaylist(
                id: String(id),
                name: item.name ?? "",
                coverURL: item.coverImgUrl.flatMap { URL(string: $0)?.upgradedToHTTPS },
                trackCount: item.trackCount ?? 0,
                creatorID: creatorID,
                isOwned: creatorID == userID,
                specialType: item.specialType,
                isSubscribed: item.subscribed
            )
        }
    }

    /// The tracks of one playlist.
    ///
    /// `v6/playlist/detail` answers with the rows inline for most playlists, but
    /// switches to id-only for large ones; the song-detail route fills those in.
    /// Handling both here keeps every caller from having to know which shape it
    /// got.
    func playlistTracks(playlistID: String) async throws -> [OnlineTrack] {
        // eapi, not weapi: this is the one route the reference library calls with
        // its default option, and the default is eapi (`encrypt: true`).
        let data = try await eapiData(
            "/api/v6/playlist/detail",
            body: ["id": playlistID, "n": 100000, "s": 8]
        )
        let response = try decode(PlaylistDetailResponse.self, from: data)
        guard let detail = response.playlist else { return [] }

        let inline = (detail.tracks ?? []).compactMap(track(from:))
        if !inline.isEmpty { return inline }

        let ids = (detail.trackIds ?? []).compactMap(\.id)
        guard !ids.isEmpty else { return [] }
        return try await songDetails(ids: ids)
    }

    /// 每日推荐. Requires a signed-in account; anonymous callers get 301.
    func dailyRecommendations() async throws -> [OnlineTrack] {
        let data = try await weapiData("v3/discovery/recommend/songs", body: [:])
        let response = try decode(DailyResponse.self, from: data)
        return (response.data?.dailySongs ?? []).compactMap(track(from:))
    }

    /// The tracks this account played most recently.
    ///
    /// Each row nests the song under `data`, but the shape has moved around
    /// between versions — `RecentEntry` accepts both the wrapped and the flat
    /// form, because an empty "最近播放" is indistinguishable from a broken one.
    func recentSongs(limit: Int = 30) async throws -> [OnlineTrack] {
        let data = try await weapiData("play-record/song/list", body: ["limit": limit])
        // The list has been served both nested (`data.list`) and flat
        // (`data` as an array). Trying both costs one decode and turns a silent
        // empty shelf into a working one.
        if let response = try? decode(RecentResponse.self, from: data) {
            return (response.data?.list ?? []).compactMap(track(from:))
        }
        if let response = try? decode(RecentFlatResponse.self, from: data) {
            return (response.data ?? []).compactMap(track(from:))
        }
        AppLog.log("Recent plays could not be decoded; the route's shape may have changed")
        return []
    }

    /// Personalized playlist recommendations, shown on the online home.
    ///
    /// Independent of the account: this route answers anonymously, so the shelf
    /// is filled even before signing in. Eight, not nine: the home prepends its
    /// own 每日推荐 card, so eight here makes the shelf exactly three grid rows.
    func recommendedPlaylists(limit: Int = 8) async throws -> [NeteasePlaylist] {
        let data = try await weapiData(
            "personalized/playlist",
            body: ["limit": limit, "total": true, "n": 1000]
        )
        let response = try decode(RecommendedPlaylistsResponse.self, from: data)
        return (response.result ?? []).compactMap { item in
            guard let id = item.id else { return nil }
            return NeteasePlaylist(
                id: String(id),
                name: item.name ?? "",
                // This route calls the cover `picUrl`, not `coverImgUrl`.
                coverURL: item.picUrl.flatMap { URL(string: $0)?.upgradedToHTTPS },
                trackCount: item.trackCount ?? 0,
                creatorID: 0,
                isOwned: false
            )
        }
    }

    private func track(from entry: RecentEntry) -> OnlineTrack? {
        if let raw = entry.data ?? entry.song ?? entry.track {
            return track(from: raw)
        }
        // Flat form: the song fields sit on the entry itself.
        guard let id = entry.id else { return nil }
        return track(
            from: RawSong(
                id: id,
                name: entry.name,
                duration: entry.dt,
                dt: entry.dt,
                artists: nil,
                ar: entry.ar,
                album: nil,
                al: entry.al
            )
        )
    }

    // MARK: - 取流与权益

    /// Resolves a stream and reports *what it grants*, not only where it is.
    ///
    /// The single-cookie app called `highQualityStreamURL` and treated "got a
    /// URL" as success. A free account gets a URL for a members-only track too —
    /// a thirty-second one — so that test reported success and the player
    /// started a trial the user did not ask for. `freeTrialInfo` (and, on older
    /// payloads, a reported length that is a fraction of the track) is the
    /// actual signal, and it is what makes "did the member account actually
    /// help?" answerable.
    ///
    /// `.notLoggedIn` is re-thrown rather than swallowed: the caller has to know
    /// the cookie is dead so it can stop using that account for the rest of the
    /// queue instead of retrying it song by song.
    func resolveStream(for track: OnlineTrack) async throws -> StreamAttempt {
        guard track.externalID.allSatisfy({ $0.isNumber }), !track.externalID.isEmpty else {
            throw OnlineMusicError.noStream
        }

        if !cookie.isEmpty {
            // 音质阶梯：从最高档往下问。服务端只会发到该账号够得着的那一档
            // （免费账号请求 hires 也会拿到 standard），返回「定论」（拿到地址
            // 或明确的权益限制）即停；「答不上来」才继续降档。这与桌面端
            // netease.js 的 levelsForCandidate 语义一致。
            for level in streamQuality.levels {
                do {
                    let data = try await weapiData(
                        "song/enhance/player/url/v1",
                        body: [
                            "ids": "[\(track.externalID)]",
                            "level": level,
                            "encodeType": streamQuality.encodeType
                        ]
                    )
                    let attempt = parseStream(data, track: track)
                    if attempt.resolution != nil || attempt.restriction != nil {
                        return attempt
                    }
                } catch let error as OnlineMusicError {
                    guard case .notLoggedIn = error else {
                        // A signature or route problem is not an entitlement
                        // answer. Falling through to the public route keeps the
                        // song audible at 128K, which is what this app did before
                        // entitlements were a concept here.
                        AppLog.log("Entitled stream route failed: \(error.localizedDescription)")
                        return try await publicStreamFallback(for: track)
                    }
                    throw error
                }
            }
        }

        return try await publicStreamFallback(for: track)
    }

    private func publicStreamFallback(for track: OnlineTrack) async throws -> StreamAttempt {
        let url = try await publicStreamURL(for: track)
        return StreamAttempt(
            resolution: StreamResolution(
                url: url,
                isPreview: false,
                previewSeconds: nil,
                quality: cookie.isEmpty ? "standard" : "outer"
            ),
            restriction: nil
        )
    }

    /// Classifies one `song/enhance/player/url/v1` answer.
    private func parseStream(_ data: Data, track: OnlineTrack) -> StreamAttempt {
        guard let response = try? decode(StreamResponse.self, from: data),
              let item = response.data?.first else {
            return StreamAttempt(resolution: nil, restriction: nil)
        }

        if let raw = item.url, !raw.isEmpty, let url = URL(string: raw)?.upgradedToHTTPS {
            let servedSeconds = item.time.map { $0 / 1000 }
            // `freeTrialInfo` has been served in both seconds and milliseconds.
            // The magnitudes are far apart, so the unit is unambiguous — reading
            // seconds as milliseconds produced a "试听 0 秒" message.
            //
            // A zero-width window is *not* a trial: the field is sometimes
            // present with `start == end` on a perfectly ordinary track, and
            // treating that as a clip would label half the library as preview.
            let trialSeconds: Double? = {
                guard let trial = item.freeTrialInfo,
                      let start = trial.start, let end = trial.end, end > start else {
                    return nil
                }
                let span = end - start
                return span > 1000 ? span / 1000 : span
            }()
            // Older payload shapes omit `freeTrialInfo` and still return a clip;
            // the reported length gives it away. The margin is wide on purpose —
            // a rounded duration must never be mistaken for a trial.
            let shortByDuration = servedSeconds.map { value in
                track.duration > 45 && value < track.duration * 0.6
            } ?? false
            let isPreview = trialSeconds != nil || shortByDuration
            let previewSeconds = trialSeconds.map { max(1, Int($0.rounded())) }
                ?? (isPreview ? Int((servedSeconds ?? 30).rounded()) : nil)
            return StreamAttempt(
                resolution: StreamResolution(
                    url: url,
                    isPreview: isPreview,
                    previewSeconds: previewSeconds,
                    quality: item.level ?? "standard"
                ),
                restriction: nil
            )
        }

        // No URL. Only two answers are definitive verdicts about entitlement;
        // everything else means "unknown, ask the next identity". A stale cookie
        // and a changed response shape look identical here, and neither is a
        // reason to stop trying the account that can still play.
        if item.code == 404 {
            return StreamAttempt(resolution: nil, restriction: .unavailable)
        }
        // `fee`: 0 free, 1 members-only, 4 paid album, 8 free at low quality.
        // Only 4 is beyond what a membership covers.
        if item.fee == 4, (item.payed ?? 0) == 0 {
            return StreamAttempt(resolution: nil, restriction: .purchaseRequired)
        }
        if item.fee == 1 {
            return StreamAttempt(resolution: nil, restriction: .membershipRequired)
        }
        return StreamAttempt(resolution: nil, restriction: nil)
    }

    /// Likes or unlikes one song, which is what "我喜欢的音乐" actually is.
    ///
    /// That playlist is not a normal playlist on the server: adding to it with
    /// `playlist/manipulate/tracks` is rejected, and the only route that works
    /// is the radio-like endpoint. That is why a song added to it from here has
    /// to go through this call rather than the shared playlist write.
    func setLiked(_ liked: Bool, externalID: String) async throws {
        _ = try await weapiData(
            "radio/like",
            body: [
                "alg": "itembased",
                "trackId": externalID,
                "like": liked,
                "time": "3"
            ]
        )
    }

    /// The ids of every track the account has marked as liked ("我喜欢的音乐").
    ///
    /// The pull half of favorite sync: the push half (`setLiked`) writes a local
    /// favorite into the cloud, this reads cloud likes another device made so
    /// they can be merged into this device's favorites list. Same route the
    /// desktop client uses; it answers `{"code":200,"ids":[...]}`.
    func likedTrackIDs(userID: Int64) async throws -> [String] {
        // `/api/` is not decoration: `eapiData` signs and routes on that
        // segment and throws `notConfigured` without it. The missing prefix is
        // why the favorite pull silently never ran.
        let data = try await eapiData("/api/song/like/get", body: ["uid": userID])
        let response = try decode(LikedIDsResponse.self, from: data)
        return (response.ids ?? []).map(String.init)
    }

    private struct LikedIDsResponse: Decodable {
        let ids: [Int]?
    }

    /// Full metadata for known provider ids. The pull half of favorite sync
    /// uses it so a song another device liked is recreated here with its real
    /// title, artist and cover instead of a bare "未知歌曲" row.
    func trackDetails(externalIDs: [String]) async throws -> [OnlineTrack] {
        let ids = externalIDs.compactMap { Int($0) }
        guard !ids.isEmpty else { return [] }
        return try await songDetails(ids: ids)
    }

    /// Creates an empty playlist on the account and returns its id.
    func createPlaylist(name: String) async throws -> String {
        let data = try await weapiData(
            "playlist/create",
            body: ["name": name, "privacy": "0", "type": "NORMAL"]
        )
        let response = try decode(CreatePlaylistResponse.self, from: data)
        guard let id = response.id, id > 0 else {
            throw OnlineMusicError.malformedResponse
        }
        return String(id)
    }

    /// Collects (收藏) or un-collects a playlist for the signed-in account.
    ///
    /// `t=1` collects, `t=2` removes. eapi, not weapi — every other *write*
    /// this provider makes (track manipulation) also goes through eapi, and
    /// the mirror proxies have been seen rejecting the weapi form of this
    /// route, which read as a bogus endpoint error. The route answers a bare
    /// `{"code":200}` with no payload to decode, so a throw on failure is the
    /// only signal. The collected playlist shows up on `user/playlist` right
    /// after the account's own playlists, which is the ordering the home
    /// relies on.
    /**
     * 收藏 / 取消收藏歌单。
     *
     * 两个方向是**两个不同的接口**，不是一个接口换参数：
     *   收藏     /api/playlist/subscribe
     *   取消收藏 /api/playlist/unsubscribe
     *
     * body 都只要 `{ id }`。曾经流行的做法是再带一个从官网抄来的静态
     * `checkToken`（body + `X-antiCheatToken` 头），但网易云从 2025 年起把这个
     * 固定值列入风控：同样的请求带上它就从成功变成 405（hana-music-api 在
     * 2026-10-09 用真实账号实测过，随后直接从库里删掉了它）。这里因此不带任何
     * 令牌，eapi 的 iPhone 身份 + 本会话 cookie 就是全部凭证。
     */
    func subscribePlaylist(id: String, subscribe: Bool) async throws {
        if subscribe {
            _ = try await eapiData("/api/playlist/subscribe", body: ["id": id])
        } else {
            _ = try await eapiData("/api/playlist/unsubscribe", body: ["id": id])
        }
    }

    /// 删除账号自己的歌单。`我的喜欢` 不允许删除，调用方要自行守卫。
    func deletePlaylist(id: String) async throws {
        _ = try await weapiData("playlist/delete", body: ["id": id])
    }

    /// Adds tracks to one of the account's own playlists.
    func addTracks(_ externalIDs: [String], to playlistID: String) async throws {
        try await manipulateTracks(externalIDs, playlistID: playlistID, op: "add")
    }

    /// Removes tracks from one of the account's own playlists.
    func removeTracks(_ externalIDs: [String], from playlistID: String) async throws {
        try await manipulateTracks(externalIDs, playlistID: playlistID, op: "del")
    }

    /// Both directions use the same route, and it is an eapi route — the same
    /// rule as playlist detail, not the weapi used by the read endpoints.
    private func manipulateTracks(
        _ externalIDs: [String],
        playlistID: String,
        op: String
    ) async throws {
        guard !externalIDs.isEmpty else { return }
        let ids = "[" + externalIDs.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        _ = try await eapiData(
            "/api/playlist/manipulate/tracks",
            body: ["op": op, "pid": playlistID, "trackIds": ids, "imme": "true"]
        )
    }

    // MARK: - 请求

    private func songDetails(ids: [Int]) async throws -> [OnlineTrack] {
        guard !ids.isEmpty else { return [] }
        // This route wants the id list as a JSON *string*, not an array — the
        // one shape difference that silently returns an empty song list.
        let payload = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        let data = try await weapiData("v3/song/detail", body: ["c": payload])
        let response = try decode(SongDetailResponse.self, from: data)
        return (response.songs ?? []).compactMap(track(from:))
    }

    /// A per-install device id, mirroring what the official client sends.
    ///
    /// Stable across launches on purpose: the platform treats a changing
    /// `deviceId` as a new device, and the value also rides along in the signed
    /// payload. Computed rather than stored because extensions cannot hold stored
    /// properties.
    private static var deviceID: String {
        let key = "sylara.ios.online.deviceID"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        let value = String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        )
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private var csrfToken: String {
        guard let range = cookie.range(of: "__csrf=") else { return "" }
        return String(cookie[range.upperBound...].prefix { $0 != ";" })
    }

    /// Base for eapi requests: use the configured API host directly.
    ///
    /// Previously this forced `music.163.com` onto `interface.music.163.com`,
    /// which on some lines resolves to a slow edge node (5~146s per request)
    /// while `music.163.com` serves `/eapi/` in ~0.1~0.5s. The desktop build
    /// hit the same issue and switched all eapi calls to `music.163.com`.
    /// Users can still opt into the interface host via the API base URL setting.
    private var eapiHost: String {
        let raw = baseURL.absoluteString
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    /**
     * 发一个 eapi 请求。
     *
     * 内部构造的 `header` 块同时进入签名 payload（`data.header`）和 Cookie 头，
     * 平台会交叉核对这两份——所以任何"要求出现在校验块里"的字段都得改这里，
     * 而不是加一个普通 HTTP 头。
     */
    func eapiData(_ uri: String, body: [String: Any], e_r: Bool? = nil) async throws -> Data {
        // The signature covers the `/api/...` path; the request itself goes to
        // `/eapi/...` on the host above.
        // The same header block goes into the signed payload and into the Cookie
        // header; the platform cross-checks them, so it is built once.
        let header: [String: String] = [
            "osver": "17.0",
            "deviceId": Self.deviceID,
            "os": "ios",
            "appver": "8.10.90",
            "versioncode": "140",
            "mobilename": "",
            "buildver": String(Int(Date().timeIntervalSince1970)),
            "resolution": "1920x1080",
            "__csrf": csrfToken,
            "channel": "netease",
            "requestId": "\(Int(Date().timeIntervalSince1970 * 1000))_"
                + String(format: "%04d", Int.random(in: 0..<1000))
        ]

        var object = body
        if let e_r { object["e_r"] = e_r }
        object["header"] = header
        guard let params = NeteaseCrypto.eapi(uri: uri, object: object) else {
            throw OnlineMusicError.encryptionRejected
        }
        // The signature covers the `/api/...` path; the request itself goes to
        // `/eapi/...` on the interface host.
        guard let pathRange = uri.range(of: "/api/") else {
            throw OnlineMusicError.notConfigured
        }
        let path = String(uri[pathRange.upperBound...])
        // Derived from the configured base so a mirror keeps working. The public
        // host answers eapi on the `interface.` subdomain, which is also where the
        // official client goes; anything else is assumed to serve `/eapi` itself.
        guard let url = URL(string: "\(eapiHost)/eapi/\(path)") else {
            throw OnlineMusicError.notConfigured
        }

        // Read-only eapi routes still need an anonymous identity when no user is
        // signed in; the dynamic-cover route answered "系统错误" without it.
        let effectiveCookie = cookie.isEmpty
            ? (try await anonymousCookie())
            : cookie
        let cookieFields = Self.cookieFields(effectiveCookie)
        var requestCookie = header
        for (key, value) in cookieFields {
            requestCookie[key] = value
        }
        var cookieHeader = requestCookie
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
        if !cookie.isEmpty {
            // The synthesized header carries no `MUSIC_U` of its own; the session
            // cookie is what actually authenticates the call.
            cookieHeader += "; " + cookie
        }

        let data = try await http.post(
            form: ["params": params],
            to: url,
            headers: [
                "Cookie": cookieHeader,
                "User-Agent": "NeteaseMusic/8.10.90.2401291540 (iPhone; iOS 17.0; Scale/3.00)"
            ]
        )
        try checkCode(in: data, path: uri)
        return data
    }

    /// Mint and cache the guest identity (`MUSIC_A`) used by read-only eapi
    /// calls. One anonymous account per install is enough; it is not a login.
    func anonymousCookie() async throws -> String {
        let key = "sylara.ios.neteaseAnonymousCookie"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }

        let username = Self.anonymousUsername()
        var object: [String: Any] = ["username": username, "csrf_token": ""]
        guard let signed = NeteaseCrypto.sign(object) else {
            throw OnlineMusicError.encryptionRejected
        }
        guard let url = URL(string: "\(baseURL.absoluteString)/weapi/register/anonimous") else {
            throw OnlineMusicError.notConfigured
        }
        let (data, response) = try await http.postWithResponse(
            form: ["params": signed.params, "encSecKey": signed.encSecKey],
            to: url,
            headers: [
                "Referer": "https://music.163.com/",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                    + "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 Edg/124.0.0.0"
            ]
        )

        struct AnonymousResponse: Decodable { let code: Int? }
        let decoded = try? JSONDecoder().decode(AnonymousResponse.self, from: data)
        guard decoded?.code == 200 else {
            throw OnlineMusicError.malformedResponse
        }

        var fields: [String: String] = [:]
        if let http = response {
            let cookies = HTTPCookie.cookies(
                withResponseHeaderFields: http.allHeaderFields as? [String: String] ?? [:],
                for: url
            )
            for value in cookies where value.name == "MUSIC_A" || value.name == "__csrf" {
                fields[value.name] = value.value
            }
        }
        // Some responses omit __csrf from the typed cookie list; preserve any
        // one the server did send so the next eapi request signs the same guest.
        if let http = response {
            for (rawKey, rawValue) in http.allHeaderFields {
                guard let name = rawKey as? String,
                      name.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
                      let value = rawValue as? String else { continue }
                let pair = value.split(separator: ";").first.map(String.init) ?? value
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let cookieName = String(parts[0]).trimmingCharacters(in: .whitespaces)
                if cookieName == "MUSIC_A" || cookieName == "__csrf" {
                    fields[cookieName] = String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        guard let musicA = fields["MUSIC_A"], !musicA.isEmpty else {
            throw OnlineMusicError.malformedResponse
        }
        let saved = fields
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
        UserDefaults.standard.set(saved, forKey: key)
        return saved
    }

    /// The guest identity NetEase's client derives from a fixed device id.
    private static func anonymousUsername() -> String {
        let deviceID = "NMUSIC"
        let xorKey = Array("3go8&$833h0k(2)2".utf8)
        let xored = Data(deviceID.utf8).enumerated().map { index, byte in
            byte ^ xorKey[index % xorKey.count]
        }
        let digest = Insecure.MD5.hash(data: Data(xored))
        let digestBase64 = Data(digest).base64EncodedString()
        return Data("\(deviceID) \(digestBase64)".utf8).base64EncodedString()
    }

    private static func cookieFields(_ cookie: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in cookie.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            fields[parts[0].trimmingCharacters(in: .whitespaces)] =
                parts[1].trimmingCharacters(in: .whitespaces)
        }
        return fields
    }

    func weapiData(
        _ path: String,
        body: [String: Any],
        cacheBust: Bool = false
    ) async throws -> Data {
        var object = body
        // Read routes mostly ignore it, but the platform rejects some of them
        // without a token that matches the cookie, and sending it costs nothing.
        let token = csrfToken
        if !token.isEmpty {
            object["csrf_token"] = token
        }
        guard let signed = NeteaseCrypto.sign(object) else {
            // Signing failing locally is indistinguishable from the server
            // rejecting it, and both mean "this request cannot be made".
            throw OnlineMusicError.encryptionRejected
        }
        // 时间戳进 URL：网关/CDN 的缓存按 URL 键，看不到加密后的 body。
        var urlString = "\(baseURL.absoluteString)/weapi/\(path)"
        if cacheBust {
            urlString += "?_t=\(Int(Date().timeIntervalSince1970 * 1000))"
        }
        guard let url = URL(string: urlString) else {
            throw OnlineMusicError.notConfigured
        }
        let data = try await http.post(
            form: ["params": signed.params, "encSecKey": signed.encSecKey],
            to: url,
            headers: headers
        )
        try checkCode(in: data, path: path)
        return data
    }

    /// weapi 加密体 POST 到 `/api/...`。
    ///
    /// 部分老接口（`v1/user/detail/{uid}`、`msg/private/history`）的实际入口是
    /// `/api/...`，body 仍要 weapi 签名。之前统一拼 `/weapi/...`，这些路径直接
    /// 返回 404/405；明文 GET 也不会被接受。
    func weapiAPIData(_ path: String, body: [String: Any]) async throws -> Data {
        var object = body
        let token = csrfToken
        if !token.isEmpty {
            object["csrf_token"] = token
        }
        guard let signed = NeteaseCrypto.sign(object) else {
            throw OnlineMusicError.encryptionRejected
        }
        guard let url = URL(string: "\(baseURL.absoluteString)/api/\(path)") else {
            throw OnlineMusicError.notConfigured
        }
        let data = try await http.post(
            form: ["params": signed.params, "encSecKey": signed.encSecKey],
            to: url,
            headers: headers
        )
        try checkCode(in: data, path: path)
        return data
    }

    /// 一次"明文 api"调用：表单字段直接 POST 到 `/api/...`，只靠 Cookie 鉴权。
    /// 一些老接口（`msg/notices` 通知列表就是）不认 weapi 加密体，只认这种方式。
    func apiData(_ path: String, form: [String: Any]) async throws -> Data {
        guard let url = URL(string: "\(baseURL.absoluteString)/api/\(path)") else {
            throw OnlineMusicError.notConfigured
        }
        let fields = form.mapValues { "\($0)" }
        let data = try await http.post(form: fields, to: url, headers: headers)
        try checkCode(in: data, path: path)
        return data
    }

    /// Turns the platform's numeric codes into errors a person can act on.    ///
    /// A `-460` in particular used to be reported as "no results", which is the
    /// most misleading outcome available: the request never reached the logic
    /// that would have produced results.
    private func checkCode(in data: Data, path: String) throws {
        struct CodeOnly: Decodable { let code: Int? }
        let code = (try? JSONDecoder().decode(CodeOnly.self, from: data))?.code
        switch code {
        case .some(200), .some(2000):
            return
        case .some(301):
            throw OnlineMusicError.notLoggedIn
        case .some(-460):
            AppLog.log("weapi rejected the signed request: \(path)")
            throw OnlineMusicError.encryptionRejected
        case .some(let value):
            AppLog.log("weapi \(path) returned code \(value)")
            throw OnlineMusicError.providerRejected(value)
        case .none:
            // No code at all: let the caller's decode report the real problem.
            return
        }
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            AppLog.log("weapi decode failed for \(T.self): \(error)")
            throw OnlineMusicError.malformedResponse
        }
    }
}

// MARK: - 响应模型

/// A resolved account plus the entitlement facts the role assignment needs.
///
/// Same data as `NeteaseAccount` with the membership expiry attached. Kept apart
/// rather than folded into `NeteaseAccount` because that type is also used for
/// display, where a date is noise.
struct NeteaseAccountProfile: Sendable {
    var account: NeteaseAccount
    /// `nil` when the endpoint returned no expiry at all — some SVIP shapes omit
    /// it. Never treat `nil` as "expired": it means unknown.
    var expiresAt: Date?
}

private struct AccountResponse: Decodable {
    struct Profile: Decodable {
        let userId: Int64?
        let nickname: String?
        let avatarUrl: String?
        /// 0 on an ordinary or lapsed account; non-zero on an active member.
        /// Used only when the vip/info endpoint gives no expiry field.
        let vipType: Int?
    }
    struct Account: Decodable {
        let id: Int64?
    }

    let account: Account?
    let profile: Profile?
}

private struct PlaylistsResponse: Decodable {
    struct Item: Decodable {
        struct Creator: Decodable {
            let userId: Int64?
        }

        let id: Int64?
        let name: String?
        let coverImgUrl: String?
        let trackCount: Int?
        let userId: Int64?
        let creator: Creator?
        /// 5 marks 我喜欢的音乐, which the server owns and cannot be edited like
        /// an ordinary playlist.
        let specialType: Int?
        /// Whether *this* account has collected the playlist. Only present when
        /// the list belongs to somebody else.
        let subscribed: Bool?
    }

    let playlist: [Item]?
}

private struct PlaylistDetailResponse: Decodable {
    struct Detail: Decodable {
        struct Creator: Decodable {
            let userId: Int64?
        }
        struct TrackID: Decodable {
            let id: Int?
        }

        let id: Int64?
        let name: String?
        let coverImgUrl: String?
        let trackCount: Int?
        let creator: Creator?
        let tracks: [RawSong]?
        let trackIds: [TrackID]?
    }

    let playlist: Detail?
}

private struct SongDetailResponse: Decodable {
    let songs: [RawSong]?
}

private struct DailyResponse: Decodable {
    struct Payload: Decodable {
        let dailySongs: [RawSong]?
    }

    let data: Payload?
}

private struct CreatePlaylistResponse: Decodable {
    let id: Int64?
}

private struct StreamResponse: Decodable {
    /// The clip window the platform attached to a members-only answer.
    ///
    /// Present means "here is the song, but only this much of it". Its absence
    /// on a payload that *did* carry a URL is what a full-length playback looks
    /// like, which is the whole difference between borrowing a membership and
    /// not.
    struct Trial: Decodable {
        let start: Double?
        let end: Double?
    }

    struct Item: Decodable {
        let url: String?
        let br: Int?
        let level: String?
        let code: Int?
        /// 0 free, 1 members-only, 4 paid album, 8 free at low quality.
        let fee: Int?
        /// 1 once the album has been bought.
        let payed: Int?
        /// Length of what was served, in milliseconds.
        let time: Double?
        let freeTrialInfo: Trial?
    }

    let data: [Item]?
}

/// VIP 信息。字段名在三代接口之间换过几次，因此全部按可选解码。
private struct VipResponse: Decodable {
    /// A paid entitlement. `expireTime` is milliseconds in the current API,
    /// seconds in some older generations.
    struct Entitlement: Decodable {
        let vipCode: Int?
        let expireTime: Double?
    }

    struct Info: Decodable {
        let vipType: Int?
        let svipType: Int?
        /// Growth level — NOT proof of membership.
        let redVipLevel: Int?
        let expireTime: Double?
        let musicPackage: Entitlement?
        let associator: Entitlement?
    }

    let data: Info?
}

/// One row of `play-record/song/list`.
///
/// Accepts both shapes the route has used: the song nested under `data` (or
/// `song`/`track`), and the song fields sitting directly on the entry.
private struct RecentEntry: Decodable {
    let data: RawSong?
    let song: RawSong?
    let track: RawSong?
    let id: Int?
    let name: String?
    let ar: [RawSong.Named]?
    let al: RawSong.Album?
    let dt: Int?
}

private struct RecentResponse: Decodable {
    struct Payload: Decodable {
        let list: [RecentEntry]?
    }

    let data: Payload?
}

/// The flat variant of the same response: `data` is the array itself.
private struct RecentFlatResponse: Decodable {
    let data: [RecentEntry]?
}

private struct RecommendedPlaylistsResponse: Decodable {
    struct Item: Decodable {
        let id: Int64?
        let name: String?
        let picUrl: String?
        let trackCount: Int?
    }

    let result: [Item]?
}
