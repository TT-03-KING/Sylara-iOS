import Foundation

/// 网易云音乐适配器，走平台对外的**明文**接口。
///
/// 桌面版用的是 `NeteaseCloudMusicApi`，那个包在 Node 里做 weapi/eapi 加密，
/// 所以能拿 320K 甚至无损。iOS 上没有这个运行环境，这里只使用不需要加密的老接口：
///
/// - 搜索  `GET /api/search/get`
/// - 歌词  `GET /api/song/lyric`
/// - 直链  `GET /song/media/outer/url`（302 到 CDN，最高 128K MP3）
///
/// 代价是音质上限较低，好处是零依赖、不需要任何 Key 或服务端。
/// 以后要做高音质，需要在这里补 weapi 加密（AES-128-CBC + RSA）后再走
/// `song_url_v1`，其余调用方不用改。
struct NeteaseMusicProvider: OnlineMusicProvider {
    let baseURL: URL
    /// The signed-in cookie header, empty when anonymous.
    ///
    /// Anonymous search works, but the platform answers a narrower result set
    /// and refuses anything that needs an account. Passed in per request rather
    /// than read from a global so a signed-out state cannot leak a stale value.
    let cookie: String
    private let http: OnlineHTTPClient

    init(
        baseURL: URL,
        cookie: String = "",
        http: OnlineHTTPClient = OnlineHTTPClient()
    ) {
        // Normalised once here: the stream URL is built by string concatenation
        // below, and a base ending in "/" would produce "//song/..." — which the
        // server answers with a 404 rather than a redirect.
        let raw = baseURL.absoluteString
        let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        self.baseURL = URL(string: trimmed) ?? baseURL
        self.cookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        self.http = http
    }

    var id: String { "netease" }
    var displayName: String { "网易云音乐" }

    /// The site expects a browser-ish request. Without a referer and a cookie
    /// the search endpoint answers with an empty result rather than an error,
    /// which is indistinguishable from "no matches" to the caller.
    private var headers: [String: String] {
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

    // MARK: - 播放地址

    func streamURL(for track: OnlineTrack) async throws -> URL {
        // The outer endpoint is a redirect to a signed CDN link that expires, so
        // nothing here is cached by the app: `AVPlayer` follows the 302 itself
        // and a failure surfaces as an unplayable item, which the player
        // already reports in words the user can act on.
        //
        // The id is validated before it becomes part of a path: a value with a
        // slash or a query separator would silently address a different URL.
        guard track.externalID.allSatisfy({ $0.isNumber }), !track.externalID.isEmpty else {
            throw OnlineMusicError.noStream
        }
        // A signed-in account is usually entitled to well above the anonymous
        // 128K, so the documented URL route is tried first. Any failure here is
        // not fatal: the public route below still produces sound, just at a
        // lower bitrate, which is better than refusing to play.
        if !cookie.isEmpty, let high = try? await highQualityStreamURL(for: track) {
            return high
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
        let data = try await weapiData("w/nuser/account/get", body: [:])
        let response = try decode(AccountResponse.self, from: data)
        guard let userID = response.profile?.userId ?? response.account?.id, userID > 0 else {
            return nil
        }
        let tier = await vipLevel(
            userID: userID,
            profileType: response.profile?.vipType
        )
        return NeteaseAccount(
            userID: userID,
            nickname: response.profile?.nickname ?? "",
            avatarURL: response.profile?.avatarUrl.flatMap { URL(string: $0)?.upgradedToHTTPS },
            vipLevel: tier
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
    private func vipLevel(userID: Int64, profileType: Int?) async -> NeteaseVipLevel {
        guard let data = try? await weapiData(
            "music-vip-membership/client/vip/info",
            body: ["userId": userID]
        ), let response = try? decode(VipResponse.self, from: data) else {
            return .none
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

        if !expiries.isEmpty {
            guard expiries.contains(where: { $0 > now }) else { return .none }
        } else {
            // No expiry field at all: fall back to the account endpoint's own
            // type flag. Never to `redVipLevel`.
            guard (profileType ?? 0) > 0 else { return .none }
        }

        if (info?.svipType ?? 0) > 0 || (profileType ?? 0) >= 11 {
            return .svip
        }
        return .vip
    }

    /// Playlists the account created plus the ones it collected.
    func userPlaylists(userID: Int64) async throws -> [NeteasePlaylist] {
        let data = try await weapiData(
            "user/playlist",
            body: ["uid": userID, "limit": 1000, "offset": 0, "includeVideo": true]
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
                specialType: item.specialType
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

    /// The best bitrate the account may stream, or `nil` to fall back.
    ///
    /// `exhigh` is 320K. The platform decides what the account qualifies for and
    /// answers with whatever it will serve, so asking for the top tier is safe:
    /// a free account simply gets a lower one back.
    func highQualityStreamURL(for track: OnlineTrack) async throws -> URL? {
        guard !cookie.isEmpty,
              !track.externalID.isEmpty,
              track.externalID.allSatisfy(\.isNumber) else {
            return nil
        }
        let data = try await weapiData(
            "song/enhance/player/url/v1",
            body: [
                "ids": "[\(track.externalID)]",
                "level": "exhigh",
                // The reference sends `flac` here regardless of level; the level
                // is what actually selects the bitrate.
                "encodeType": "flac"
            ]
        )
        let response = try decode(StreamResponse.self, from: data)
        guard let raw = response.data?.first?.url, !raw.isEmpty else { return nil }
        return URL(string: raw)?.upgradedToHTTPS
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
    func subscribePlaylist(id: String, subscribe: Bool) async throws {
        _ = try await eapiData(
            "/api/playlist/subscribe",
            body: ["id": id, "t": subscribe ? 1 : 2]
        )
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

    /// Base for eapi requests: the `interface.` host for the public service,
    /// the configured base otherwise.
    private var eapiHost: String {
        let host = baseURL.host ?? "music.163.com"
        if host == "music.163.com" { return "https://interface.music.163.com" }
        if host.hasPrefix("interface.") { return "\(baseURL.scheme ?? "https")://\(host)" }
        return baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
    }

    private func eapiData(_ uri: String, body: [String: Any]) async throws -> Data {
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

        var cookieHeader = header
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

    private func weapiData(_ path: String, body: [String: Any]) async throws -> Data {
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
        guard let url = URL(string: "\(baseURL.absoluteString)/weapi/\(path)") else {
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

    /// Turns the platform's numeric codes into errors a person can act on.
    ///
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

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            AppLog.log("weapi decode failed for \(T.self): \(error)")
            throw OnlineMusicError.malformedResponse
        }
    }
}

// MARK: - 响应模型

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
    struct Item: Decodable {
        let url: String?
        let br: Int?
        let level: String?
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
