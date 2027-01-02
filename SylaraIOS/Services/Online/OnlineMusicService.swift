import Foundation
import ImageIO
import Observation
import UIKit

/// Drives online search: debouncing, paging, and the provider call that turns a
/// stored song back into something playable.
///
/// This is the iOS counterpart of `services/music/index.js` on the desktop side,
/// with one structural difference: there is no local proxy process, so the
/// stream URL is resolved here, on demand, right before playback. Nothing about
/// a resolved URL is persisted — those links expire, and a queue that stored one
/// would be dead within the hour.
@MainActor
@Observable
final class OnlineMusicService {
    /// Text the user is searching for, mirrored so the view can bind to it.
    private(set) var query = ""
    private(set) var tracks: [OnlineTrack] = []
    private(set) var isSearching = false
    private(set) var isLoadingMore = false
    private(set) var hasMore = false
    private(set) var errorMessage: String?
    /// True once a search has produced an answer, so the empty state can tell
    /// "nothing typed yet" from "nothing found".
    private(set) var hasSearched = false

    // MARK: 首页（账号 / 每日推荐 / 我的歌单）

    private(set) var account: NeteaseAccount?
    private(set) var myPlaylists: [NeteasePlaylist] = []
    private(set) var dailyTracks: [OnlineTrack] = []
    private(set) var recentTracks: [OnlineTrack] = []
    /// Track lists fetched this session, keyed by playlist id.
    @ObservationIgnored private var playlistTrackCache: [String: [OnlineTrack]] = [:]
    private(set) var recommendedPlaylists: [NeteasePlaylist] = []
    // 首页内容货架
    private(set) var banners: [OnlineBanner] = []
    private(set) var newAlbums: [OnlineAlbumSummary] = []
    private(set) var toplists: [OnlineChart] = []
    private(set) var topArtists: [OnlineArtist] = []
    private(set) var hotPlaylists: [NeteasePlaylist] = []
    private(set) var isLoadingHome = false
    private(set) var homeError: String?
    @ObservationIgnored private var isRefreshingAccount = false
    @ObservationIgnored private var hasLoadedHome = false
    /// Bumped whenever the cached home is invalidated.
    @ObservationIgnored private var homeGeneration = 0

    @ObservationIgnored private let settings: AppSettings
    /// The signed-in account. Exposed because the settings screen and the login
    /// sheet both read and write it.
    let session: OnlineSession
    @ObservationIgnored private let http = OnlineHTTPClient()
    @ObservationIgnored private let lyricsFallback = LRCLIBLyricsFallback()
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// Bumped per search so a slow response from an abandoned query cannot
    /// overwrite the results of the query that replaced it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lyricsCache: [String: OnlineLyricsPayload] = [:]
    @ObservationIgnored private var commentsCache: [String: OnlineCommentsPage] = [:]
    @ObservationIgnored private var commentPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsMisses: Set<String> = []
    @ObservationIgnored private var artworkCache: [String: Data] = [:]
    /// 个人主页的统计数字（等级/听歌/关注/粉丝）。这些数字 rarely change in a
    /// session, but `userDetail` 的三级回退失败时要发三次请求；没有缓存时每次
    /// 切回「我的」都会重放这一串，页面明显卡顿。
    ///
    /// Not `private`: `cachedUserDetail` lives in `OnlineUserProfile.swift`, and
    /// Swift's `private` does not reach an extension in another file.
    @ObservationIgnored var userDetailCache: [Int64: CachedUserDetail] = [:]

    /// Tracks the provider said cannot be played, with the reason.
    ///
    /// Session-only, and cleared when the identity layout changes: the answer
    /// belongs to a specific entitlement, so a re-login or a purchase should not
    /// need an app restart to be believed. Without it, an unplayable song in a
    /// queue cost one round trip per retry, and skipping back and forth through
    /// a playlist multiplied that.
    @ObservationIgnored private var unplayableTracks: [String: StreamRestriction] = [:]

    /// The session's identity layout at the time the caches above were filled.
    @ObservationIgnored private var observedIdentityEpoch = 0

    /// Last reason playback had to fall back to a lesser account, for the
    /// player's one-line explanation.
    private(set) var entitlementWarning: String?

    // MARK: - 歌手卡片

    /// 当前搜索词命中的歌手（第一个结果）。搜索页顶部那张卡片的来源；nil 表示
    /// 没有命中或还没返回。卡片上的简介在命中后单独取一次轻请求。
    private(set) var artistMatch: OnlineArtist?
    private(set) var artistBrief: String?
    @ObservationIgnored private var artistTask: Task<Void, Never>?
    @ObservationIgnored private var artistGeneration = 0

    init(settings: AppSettings) {
        self.settings = settings
        self.session = OnlineSession()
        self.observedIdentityEpoch = session.identityEpoch
    }

    var isEnabled: Bool { settings.onlineSearchEnabled }

    var providerName: String { provider?.displayName ?? "在线音源" }

    /// The signed-in content account, for the settings header and profile screen.
    var contentAccount: OnlineAccount? { session.contentAccount }

    // MARK: - 身份路由

    /// The validated source address, or `nil` when it cannot be used.
    ///
    /// One place owns the three checks (off, not a URL, not https); every
    /// identity below reuses it, so a mirror address behaves identically for
    /// browsing and for streaming.
    private var configuredBaseURL: URL? {
        guard settings.onlineSearchEnabled else { return nil }
        let raw = settings.onlineAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = URL(string: raw), let scheme = url.scheme else {
            return nil
        }
        // Plain http would be blocked by App Transport Security on the device,
        // and a silent block reads as "the server is down".
        guard scheme.lowercased() == "https" else { return nil }
        return url
    }

    /// A provider bound to exactly one account's cookie.
    ///
    /// One cookie per instance is the entire safety property: two `MUSIC_U`
    /// values in one `Cookie` header is ambiguous, and the server picks one —
    /// which produced "the like landed on the wrong account" style bugs in the
    /// desktop build before identities were explicit.
    /// 当前网络应有的音质上限。缓冲超时降档时由调用方传 override。
    var currentStreamQualityPreference: StreamQualityPreference {
        streamQuality()
    }

    /// 音质选项已去掉（Wi-Fi/蜂窝两个档位都不再提供）：在线流恒按最高档
    /// Hi-Res 请求；`override` 只用于缓冲超时等内部临时降档。
    private func streamQuality(override: StreamQualityPreference? = nil) -> StreamQualityPreference {
        if let override { return override }
        return .hires
    }

    private func makeProvider(
        cookie: String,
        qualityOverride: StreamQualityPreference? = nil
    ) -> NeteaseMusicProvider? {
        guard let baseURL = configuredBaseURL else { return nil }
        return NeteaseMusicProvider(
            baseURL: baseURL,
            cookie: cookie,
            streamQuality: streamQuality(override: qualityOverride)
        )
    }

    /// Reads and writes: playlists, daily picks, likes, recent plays.
    /// Internal so the other Online/* extension files can route through it.
    var contentAPI: NeteaseMusicProvider? {
        makeProvider(cookie: session.contentCookie)
    }

    /// Streaming only. Falls back to the content cookie when no separate
    /// entitlement account is designated — that is the single-account behaviour
    /// the app had before, without a special case at the call sites.
    private var playbackAPI: NeteaseMusicProvider? {
        let cookie = session.playbackCookie
        return makeProvider(cookie: cookie.isEmpty ? session.contentCookie : cookie)
    }

    private var anonymousAPI: NeteaseMusicProvider? {
        makeProvider(cookie: "")
    }

    /// Why the configured source cannot be used, in words the user can act on.
    ///
    /// The provider used to be `nil` for three different reasons — empty, not a
    /// URL, not https — and every one of them surfaced as "还没有配置在线音源地址",
    /// which is wrong and unhelpful for two of the three.
    var configurationIssue: String? {
        let raw = settings.onlineAPIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "还没有填写音源地址。" }
        guard let url = URL(string: raw), let scheme = url.scheme else {
            return "地址格式不正确，需要以 https:// 开头。"
        }
        if scheme.lowercased() != "https" {
            return "只支持 https 地址；http 会被系统直接拦截，表现为“没有反应”。"
        }
        return nil
    }

    private var provider: OnlineMusicProvider? { contentAPI }

    // MARK: - 搜索

    /// Debounced entry point, called on every keystroke.
    ///
    /// Typing "七里香" used to be three requests; each one replaced the results
    /// under the user's finger and could finish out of order.
    func search(_ text: String) {
        query = text
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            generation += 1
            tracks = []
            offset = 0
            hasMore = false
            hasSearched = false
            errorMessage = nil
            artistMatch = nil
            artistBrief = nil
            isSearching = false
            return
        }
        isSearching = true
        errorMessage = nil
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.runSearch(trimmed, resetting: true)
        }
    }

    func searchImmediately(_ text: String) {
        searchTask?.cancel()
        query = text
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        errorMessage = nil
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSearch(trimmed, resetting: true)
        }
    }

    func loadMore() {
        guard hasMore, !isSearching, !isLoadingMore else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isLoadingMore = true
        let currentGeneration = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSearch(trimmed, resetting: false, generation: currentGeneration)
        }
    }

    /// Called when the last row scrolls into view.
    func loadMoreIfNeeded(current track: OnlineTrack) {
        guard let index = tracks.firstIndex(of: track) else { return }
        guard index >= tracks.count - 3 else { return }
        loadMore()
    }

    private func runSearch(
        _ text: String,
        resetting: Bool,
        generation expectedGeneration: Int? = nil
    ) async {
        if resetting {
            generation += 1
            offset = 0
        }
        let currentGeneration = expectedGeneration ?? generation
        guard let provider else {
            isSearching = false
            isLoadingMore = false
            errorMessage = OnlineMusicError.notConfigured.localizedDescription
            return
        }

        do {
            let page = try await provider.search(query: text, limit: 30, offset: offset)
            guard currentGeneration == generation else { return }
            tracks = resetting ? page.tracks : tracks + page.tracks
            offset += page.tracks.count
            hasMore = page.hasMore && !page.tracks.isEmpty
            hasSearched = true
            errorMessage = nil
            AppLog.log("Online search '\(text)' returned \(page.tracks.count) (offset \(offset))")
            // 歌手卡片与歌曲搜索并行：命中则先出头像和名字，简介随后到。
            if resetting {
                lookupArtist(for: text)
            }
        } catch is CancellationError {
            // A cancelled request is the expected outcome of typing fast.
        } catch {
            guard currentGeneration == generation else { return }
            AppLog.log("Online search failed: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
            if resetting {
                tracks = []
                hasSearched = true
            }
            hasMore = false
        }
        // Only the search that is still current owns the progress flags. A
        // response that arrived late must not clear the spinner of the query
        // the user has already typed.
        if currentGeneration == generation {
            isSearching = false
            isLoadingMore = false
        }
    }

    /// 当前搜索词的歌手查找：主条目 + 轻量简介，两次独立请求，各自到了就各自
    /// 上屏。带 generation 校验，迟到的响应不会覆盖新搜索的结果。
    private func lookupArtist(for text: String) {
        artistTask?.cancel()
        artistGeneration += 1
        let ticket = artistGeneration
        artistMatch = nil
        artistBrief = nil
        artistTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if let artist = try await self.contentAPI?.searchArtist(query: text) {
                    guard !Task.isCancelled, ticket == self.artistGeneration else { return }
                    self.artistMatch = artist
                    if let brief = try? await self.contentAPI?.artistBrief(externalID: artist.externalID),
                       !brief.isEmpty, ticket == self.artistGeneration {
                        self.artistBrief = Self.honorLine(from: brief)
                    }
                }
            } catch {
                // 歌手卡片是锦上添花：搜索本身成功而卡片失败时，安静地没有卡片。
                AppLog.log("Artist match lookup failed: \(error.localizedDescription)")
            }
        }
    }

    /// 歌手主页数据。失败返回 nil，由页面自己给出错误态。
    func artistDetail(_ artist: OnlineArtist) async -> OnlineArtistPage? {
        guard let provider = contentAPI else { return nil }
        return try? await provider.artistDetail(externalID: artist.externalID)
    }

    /// 按名字搜歌手（播放页只知道歌手名时的第一步）。
    func artistSearch(matching name: String) async throws -> OnlineArtist? {
        guard let provider = contentAPI else { throw OnlineMusicError.notConfigured }
        return try await provider.searchArtist(query: name)
    }

    /// 简介里挑一句话给搜索卡片用：第一句（到句号/分号/换行为止），最多 40 字。
    /// 真正想读完整简介就去歌手主页。
    static func honorLine(from brief: String) -> String {
        let separators = CharacterSet(charactersIn: "。；;！!\n")
        let first = brief.components(separatedBy: separators).first ?? brief
        return String(first.trimmingCharacters(in: .whitespaces).prefix(40))
    }

    func clear() {
        searchTask?.cancel()
        generation += 1
        query = ""
        tracks = []
        offset = 0
        hasMore = false
        hasSearched = false
        isSearching = false
        isLoadingMore = false
        errorMessage = nil
        artistTask?.cancel()
        artistMatch = nil
        artistBrief = nil
        // Home is deliberately *not* cleared here: `clear()` also runs when the
        // search field is emptied, and wiping the home state then made every
        // return to the home screen refetch four endpoints. Sign-in and sign-out
        // call `clearHome()` explicitly, which is when it actually matters.
    }

    // MARK: - 播放

    /// A stored online song expressed as a provider row, so it can be handed to
    /// the same code that resolved the URL when it was first searched.
    func track(for song: Song) -> OnlineTrack? {
        guard song.source == .online,
              let externalID = song.externalID,
              let providerID = song.onlineProviderID else {
            return nil
        }
        return OnlineTrack(
            providerID: providerID,
            externalID: externalID,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            artworkURL: nil
        )
    }

    /// Resolves what this song plays as, under the current identity layout.
    ///
    /// This is the heart of entitlement sharing, and it is expressed as an
    /// ordered walk over accounts rather than a "current account" lookup,
    /// because the right answer depends on the song:
    ///
    /// 1. **The designated playback account**, when it is an active member and
    ///    its cookie is not known to be dead. A full-length answer here ends the
    ///    walk — this is the case the whole feature exists for.
    /// 2. **The content account.** Reached when there is no member account, when
    ///    the member account is expired or was just rejected, or when the member
    ///    account answered with a clip anyway (a paid album is not covered by a
    ///    membership, and asking a *less* entitled account cannot improve it).
    /// 3. **Anonymous**, as a last resort: it still yields the public 128K route
    ///    for tracks that need no login at all.
    ///
    /// A URL is not treated as success. The provider returns a thirty-second
    /// clip for a members-only track under a free account, so the walk keeps the
    /// first preview it finds and only stops early on a full-length answer — the
    /// caller then knows playback is a trial instead of believing it worked.
    func resolveStream(
        for song: Song,
        qualityOverride: StreamQualityPreference? = nil
    ) async throws -> PlaybackResolution {
        guard configuredBaseURL != nil else { throw OnlineMusicError.notConfigured }
        guard let track = track(for: song) else { throw OnlineMusicError.noStream }
        if let known = unplayableTracks[track.id] { throw error(for: known) }

        var candidates: [(provider: NeteaseMusicProvider, identity: OnlineRequestIdentity, label: String)] = []
        var triedCookies: Set<String> = []

        // 1. The entitlement account. Skipped when it is the content account
        // itself (one account serving both roles is just the ordinary case and
        // should not be reported as "borrowing"), when it is a non-member (it
        // would only repeat what the content account can do), when its
        // membership has lapsed, or when its cookie was rejected recently.
        if let member = session.playbackAccount,
           member.slot != session.contentAccountSlot,
           member.isMemberEntitled,
           session.isUsableForPlayback(member.slot),
           let provider = makeProvider(cookie: session.playbackCookie, qualityOverride: qualityOverride) {
            candidates.append((provider, .playback, member.displayName))
            triedCookies.insert(session.playbackCookie)
        }

        // 2. The content account, with all of its own (lack of) entitlement.
        if let content = session.contentAccount, !session.contentCookie.isEmpty,
           !triedCookies.contains(session.contentCookie),
           let provider = makeProvider(cookie: session.contentCookie, qualityOverride: qualityOverride) {
            candidates.append((provider, .content, content.displayName))
            triedCookies.insert(session.contentCookie)
        }

        // 3. Anonymous.
        if !triedCookies.contains(""),
           let provider = makeProvider(cookie: "", qualityOverride: qualityOverride) {
            candidates.append((provider, .anonymous, "未登录"))
        }

        var bestPreview: PlaybackResolution?
        // Why the privileged account is not in the walk, when it was supposed to
        // be. Set before the loop so a preview from the content account carries
        // the reason instead of a bare "试听 30 秒".
        var degradedNote: String? = {
            guard let member = session.playbackAccount,
                  member.slot != session.contentAccountSlot,
                  !member.isMemberEntitled else { return nil }
            return member.credential == .expired
                ? "会员账号登录已失效，正在用内容账号的权限播放。"
                : "会员账号已过期，正在用内容账号的权限播放。"
        }()
        if let note = degradedNote { entitlementWarning = note }

        for candidate in candidates {
            if Task.isCancelled { throw CancellationError() }
            do {
                let attempt = try await candidate.provider.resolveStream(for: track)

                if let stream = attempt.resolution {
                    let resolution = PlaybackResolution(
                        url: stream.url,
                        isPreview: stream.isPreview,
                        previewSeconds: stream.previewSeconds,
                        source: source(for: candidate.identity, label: candidate.label),
                        note: candidate.identity == .playback ? nil : degradedNote,
                        quality: stream.quality
                    )
                    if !stream.isPreview {
                        // The warning is about the *layout*, not this song, so a
                        // full-length answer from the content account must not
                        // clear a membership that is still gone.
                        entitlementWarning = candidate.identity == .playback ? nil : degradedNote
                        return resolution
                    }
                    // A clip is the best this account can do, and the accounts
                    // after it are strictly less entitled — stop here rather
                    // than spending another round trip to learn the same thing.
                    bestPreview = resolution
                    break
                }

                if let restriction = attempt.restriction {
                    // A verdict about the track, not about the account: no
                    // fallback can fix it, and retrying it every play is waste.
                    unplayableTracks[track.id] = restriction
                    throw error(for: restriction)
                }
                // Neither: no usable answer from this identity. Try the next.
                AppLog.log(
                    "Stream unresolved as \(candidate.identity); trying next identity"
                )
            } catch let error as OnlineMusicError {
                guard case .notLoggedIn = error else { throw error }
                // The cookie itself is dead. Record it so the rest of the queue
                // skips this account, then continue with the next identity —
                // losing the member account must not stop playback.
                switch candidate.identity {
                case .playback:
                    if let slot = session.playbackAccountSlot {
                        session.markExpired(slot)
                    }
                    degradedNote = "权益账号登录已失效，正在用内容账号的权限播放。"
                    AppLog.log("Playback account rejected; falling back to the content account")
                case .content:
                    if let slot = session.contentAccountSlot {
                        session.markExpired(slot)
                    }
                    degradedNote = "内容账号登录已失效，正在用未登录状态播放。"
                case .anonymous:
                    break
                }
                entitlementWarning = degradedNote
                continue
            }
        }

        if let bestPreview {
            entitlementWarning = bestPreview.note
            return bestPreview
        }
        throw OnlineMusicError.noStream
    }

    private func source(for identity: OnlineRequestIdentity, label: String) -> PlaybackSource {
        switch identity {
        case .playback: return .memberAccount(label)
        case .content: return .contentAccount(label)
        case .anonymous: return .anonymous
        }
    }

    private func error(for restriction: StreamRestriction) -> OnlineMusicError {
        switch restriction {
        case .membershipRequired: return .membershipRequired
        case .purchaseRequired: return .purchaseRequired
        case .unavailable: return .noStream
        }
    }

    // MARK: - 歌词

    /// How many passes the lyrics lookup makes before settling on a miss, and
    /// how long it waits between passes.
    ///
    /// Song start is when the connection is busiest — stream, artwork and this
    /// request all fire together — so a single failed round trip used to lock in
    /// a session-long "no lyrics". Two retries a second apart rescue the
    /// transient failures without meaningfully delaying the real answer.
    private static let lyricsFetchAttempts = 3
    private static let lyricsRetryDelay: TimeInterval = 1.2

    /// Provider lyrics first, lrclib second.
    ///
    /// Order matters: the platform's own lyric is timed against the exact
    /// master being streamed, while lrclib's is timed against whatever release
    /// its uploader had. A wrong offset is worse than no lyrics.
    func lyrics(for song: Song) async -> OnlineLyricsPayload? {
        guard let track = track(for: song) else { return nil }
        let cacheKey = track.id
        if let cached = lyricsCache[cacheKey] { return cached }
        if lyricsMisses.contains(cacheKey) { return nil }

        for attempt in 0..<Self.lyricsFetchAttempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(Self.lyricsRetryDelay * 1_000_000_000))
                if Task.isCancelled { return nil }
            }

            if let provider, let payload = try? await provider.lyrics(for: track), !payload.isEmpty {
                lyricsCache[cacheKey] = payload
                return payload
            }

            if let text = await lyricsFallback.lyrics(
                title: track.title,
                artist: track.artist,
                album: track.album
            ) {
                let payload = OnlineLyricsPayload(lrc: text, translation: nil)
                lyricsCache[cacheKey] = payload
                return payload
            }
        }

        // Negative results are remembered for the session only. Keeping them
        // forever would hide a lyric that appears later on either service.
        lyricsMisses.insert(cacheKey)
        return nil
    }

    /// Drops the lyrics cache and the session miss for one song, so a manual
    /// refresh genuinely re-asks both sources instead of replaying "no lyrics".
    func clearLyricsCache(for song: Song) {
        guard let track = track(for: song) else { return }
        lyricsCache.removeValue(forKey: track.id)
        lyricsMisses.remove(track.id)
    }

    // MARK: - 首页

    /// Re-fetches just the account (nickname, VIP tier, membership expiry)
    /// without rebuilding the whole shelf.
    ///
    /// VIP state changes outside the app — a subscription lapsing, a pass
    /// expiring — and the home is cached for the session, so the badge kept
    /// showing a tier the account no longer had until the app was restarted.
    /// With two roles there is a second reason: whether the playback account may
    /// still serve full-length audio is decided from this answer, so a lapsed
    /// membership has to become visible without restarting.
    func refreshAccount() async {
        guard let contentAPI, session.isLoggedIn else { return }
        if isRefreshingAccount { return }
        isRefreshingAccount = true
        defer { isRefreshingAccount = false }

        if let slot = session.contentAccountSlot {
            do {
                if let profile = try await contentAPI.accountProfile() {
                    account = profile.account
                    session.updateProfile(slot: slot, profile: profile)
                    // The settings header's "个性标签" comes from the user
                    // detail route, which is a separate request: refreshed at
                    // most every ten minutes so landing on Settings does not
                    // fire it every time.
                    if lastSignatureAt == nil || Date().timeIntervalSince(lastSignatureAt!) > 600 {
                        lastSignatureAt = Date()
                        if let detail = try? await contentAPI.userDetail(userID: profile.account.userID) {
                            contentAccountSignature = detail.signature
                        }
                    }
                }
            } catch {
                // A failed refresh keeps the cached account; nothing on screen
                // depends on this call succeeding.
                AppLog.log("Account refresh failed: \(error.localizedDescription)")
            }
        }
        await verifyPlaybackAccount()
    }

    /// Invoked with the cloud likes after each successful pull. The app wires
    /// this to `LibraryStore.mergeOnlineLiked(tracks:)`.
    @ObservationIgnored var onOnlineLikedFetched: (([OnlineTrack]) -> Void)?
    @ObservationIgnored private var lastLikedPullAt: Date?
    /// The content account's 个性标签, refreshed alongside the profile.
    private(set) var contentAccountSignature: String?
    @ObservationIgnored private var lastSignatureAt: Date?

    /// Pulls 我喜欢的音乐 from the cloud and hands it to the merge hook.
    ///
    /// Called from launch, the favorites screen and Settings, so a like made on
    /// the computer appears here without waiting for a song change. Throttled
    /// (ten minutes) unless `force` — the favorites screen reappears often, and
    /// each pull is two round trips.
    ///
    /// Kept separate from `refreshAccount`: the old version piggy-backed on the
    /// home refresh, which only runs once the online home has loaded — opening
    /// Settings directly meant no pull ever happened.
    func pullOnlineLiked(force: Bool = false) async {
        guard isEnabled, session.isLoggedIn else { return }
        if !force, let last = lastLikedPullAt, Date().timeIntervalSince(last) < 600 { return }
        lastLikedPullAt = Date()
        guard let liked = await fetchOnlineLikedTracks() else { return }
        // 拉取成功 = 网络刚被证明可用，正是补投积压喜欢写操作的时刻。
        await flushPendingLikes()
        onOnlineLikedFetched?(liked)
    }

    // MARK: - 喜欢的补投队列

    /// 推送失败（断网、接口抖动、账号失效又恢复）的喜欢写操作。
    private struct PendingLike: Codable {
        let externalID: String
        let liked: Bool
        let at: Date
    }

    private static let pendingLikesKey = "sylara.pendingOnlineLikes"

    /// 一次没写进去的喜欢先记下来，等下一次拉通云端时补投——离线时按下的
    /// 收藏最终也能到达网易云，而不是悄悄丢掉、两端从此对不上。
    ///
    /// 同一首歌只留最新一条：连按两下收藏，中间那次失败的写没有意义。
    func queuePendingLike(externalID: String, liked: Bool) {
        guard !externalID.isEmpty else { return }
        var pending = Self.loadPendingLikes()
        pending.removeAll { $0.externalID == externalID }
        pending.append(PendingLike(externalID: externalID, liked: liked, at: Date()))
        // 上限兜底：队列再长也只是在猜用户的意图，太旧的不如让用户再点一次。
        if pending.count > 200 {
            pending.removeFirst(pending.count - 200)
        }
        Self.savePendingLikes(pending)
        AppLog.log("Queued pending like id=\(externalID) liked=\(liked), queue=\(pending.count)")
    }

    private static func loadPendingLikes() -> [PendingLike] {
        guard let data = UserDefaults.standard.data(forKey: pendingLikesKey) else { return [] }
        return (try? JSONDecoder().decode([PendingLike].self, from: data)) ?? []
    }

    private static func savePendingLikes(_ likes: [PendingLike]) {
        if let data = try? JSONEncoder().encode(likes) {
            UserDefaults.standard.set(data, forKey: pendingLikesKey)
        }
    }

    /// 按序补投，成功的出队、失败的留在队里等下一次。只该在拉取成功（网络
    /// 刚被证明可用）之后调用，否则只是在把失败重复一遍。
    private func flushPendingLikes() async {
        let pending = Self.loadPendingLikes()
        guard !pending.isEmpty, let api = contentAPI else { return }
        var remaining: [PendingLike] = []
        for like in pending {
            do {
                try await api.setLiked(like.liked, externalID: like.externalID)
                AppLog.log("Flushed pending like id=\(like.externalID) liked=\(like.liked)")
            } catch {
                AppLog.log("Pending like flush failed id=\(like.externalID): \(error.localizedDescription)")
                remaining.append(like)
            }
        }
        Self.savePendingLikes(remaining)
    }

    // MARK: - 评论

    /// Comments under a song, hot or latest. Only online songs carry a
    /// provider id, which is what the comment routes key on.
    func comments(
        for song: Song,
        sort: OnlineCommentSort,
        offset: Int = 0,
        beforeTime: Double = 0
    ) async throws -> OnlineCommentsPage {
        guard let trackID = externalID(matching: song) else {
            throw OnlineMusicError.notConfigured
        }
        return try await comments(
            trackID: trackID,
            sort: sort,
            offset: offset,
            beforeTime: beforeTime
        )
    }

    func comments(
        trackID: String,
        sort: OnlineCommentSort,
        offset: Int = 0,
        beforeTime: Double = 0
    ) async throws -> OnlineCommentsPage {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        // 第一页按曲目+排序缓存：切回来或预取命中时点开评论页直接秒出
        let cacheKey = "\(trackID)|\(sort.rawValue)"
        if offset == 0, beforeTime == 0, let cached = commentsCache[cacheKey] {
            return cached
        }
        let page = try await contentAPI.comments(
            trackID: trackID,
            sort: sort,
            offset: offset,
            beforeTime: beforeTime
        )
        if offset == 0, beforeTime == 0 {
            // 只留最近 100 首歌的首页评论，避免长时间使用累积内存
            if commentsCache.count >= 100, let oldest = commentsCache.keys.first {
                commentsCache.removeValue(forKey: oldest)
            }
            commentsCache[cacheKey] = page
        }
        return page
    }

    /// 切歌 2 秒后后台预取第一页热评；已切走或本地无对应在线曲目则静默放弃。
    func prefetchComments(for song: Song) {
        commentPrefetchTask?.cancel()
        guard externalID(matching: song) != nil else { return }
        commentPrefetchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard let trackID = self.externalID(matching: song) else { return }
            _ = try? await self.comments(trackID: trackID, sort: .hot)
        }
    }

    func likeComment(_ like: Bool, trackID: String, commentID: Int) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.likeComment(trackID: trackID, commentID: commentID, like: like)
    }

    func likeComment(_ like: Bool, song: Song, commentID: Int) async throws {
        guard let trackID = externalID(matching: song) else {
            throw OnlineMusicError.notConfigured
        }
        try await likeComment(like, trackID: trackID, commentID: commentID)
    }

    func sendComment(_ content: String, trackID: String, replyingTo commentID: Int? = nil) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.sendComment(trackID: trackID, content: content, replyingTo: commentID)
    }

    func sendComment(_ content: String, song: Song, replyingTo commentID: Int? = nil) async throws {
        guard let trackID = externalID(matching: song) else {
            throw OnlineMusicError.notConfigured
        }
        try await sendComment(content, trackID: trackID, replyingTo: commentID)
    }

    /// Re-verifies the entitlement account, at most once every few minutes.
    ///
    /// Throttled because this runs on every home appearance and pulls two
    /// endpoints; a lapsed membership does not need to be discovered twice a
    /// minute. `force` is for the account screen, where the user is looking
    /// straight at the answer.
    func verifyPlaybackAccount(force: Bool = false) async {
        guard let member = session.playbackAccount, member.slot != session.contentAccountSlot else {
            return
        }
        if !force, let last = member.lastVerifiedAt,
           Date().timeIntervalSince(last) < 300 {
            return
        }
        guard let provider = makeProvider(cookie: session.playbackCookie) else { return }
        do {
            guard let profile = try await provider.accountProfile() else {
                session.markExpired(member.slot)
                entitlementWarning = "权益账号登录已失效，已回退到内容账号的权限。"
                return
            }
            let wasEntitled = member.isMemberEntitled
            session.updateProfile(slot: member.slot, profile: profile)
            if wasEntitled, !profile.account.vipLevel.isPaid {
                entitlementWarning = "权益账号的会员已到期，播放会回退到内容账号的权限。"
                AppLog.log("Playback account membership lapsed: \(profile.account.nickname)")
            } else if wasEntitled == false, profile.account.vipLevel.isPaid {
                entitlementWarning = nil
            }
        } catch let error as OnlineMusicError {
            if case .notLoggedIn = error {
                session.markExpired(member.slot)
                entitlementWarning = "权益账号登录已失效，已回退到内容账号的权限。"
            } else {
                // A transport failure says nothing about the credential.
                AppLog.log("Playback account verification failed: \(error.localizedDescription)")
            }
        } catch {
            AppLog.log("Playback account verification failed: \(error.localizedDescription)")
        }
    }

    /// Light account refresh for tab re-appearances, where the full load would
    /// be a session-cache hit anyway.
    func refreshAccountIfLoaded() async {
        guard hasLoadedHome else { return }
        await refreshAccount()
    }

    /// Loads the account, its playlists and the daily recommendations.
    ///
    /// Cached for the session unless `force` is set: the daily list changes once
    /// a day, and re-requesting it on every tab switch spends the endpoint's
    /// rate limit for nothing.
    ///
    /// `force` also supersedes a load that is still in flight: the pull-to-
    /// refresh often happens while the cold load from entering the tab is still
    /// running, and returning early there would spin the indicator for nothing
    /// and leave the shelf stale.
    func loadHome(force: Bool = false) async {
        guard let contentAPI else {
            homeError = configurationIssue ?? OnlineMusicError.notConfigured.localizedDescription
            return
        }
        // Before the cache short-circuit: switching accounts has to invalidate
        // the shelf, not be short-circuited by it.
        syncIdentityIfNeeded()
        if !force, hasLoadedHome { return }
        if isLoadingHome, !force { return }

        // Everything below runs after an `await`, and the account or the source
        // address can change in between — a sign-out, a settings import, a new
        // address. Without this counter a request that started before the change
        // wrote the previous account's shelf onto the new, empty one.
        //
        // Bumping it here also strands the writes of any load that was already
        // running: every one of its results is checked against the generation,
        // so the superseded run can never land stale data on top of the fresh
        // one.
        homeGeneration += 1
        let generation = homeGeneration
        isLoadingHome = true
        homeError = nil
        defer {
            if generation == homeGeneration { isLoadingHome = false }
        }

        do {
            let playlists = try await contentAPI.recommendedPlaylists()
            guard generation == homeGeneration else { return }
            recommendedPlaylists = playlists
        } catch is CancellationError {
            return
        } catch {
            guard generation == homeGeneration else { return }
            // 强刷时保留旧数据：中途清空会让区块塌下去再弹回来（布局跳动），
            // 只有冷加载（本来就没数据）才需要置空。
            if !hasLoadedHome { recommendedPlaylists = [] }
            homeError = error.localizedDescription
            AppLog.log("Online recommended playlists failed: \(error.localizedDescription)")
        }

        // 货架数据独立加载：任一接口失败只空那一块，不影响每日推荐/账号/歌单。
        await loadShelves(api: contentAPI, generation: generation)

        do {
            let resolved = try await contentAPI.accountProfile()
            guard generation == homeGeneration else { return }
            guard let resolved else {
                // A rejected cookie answers 301 rather than throw here, so this
                // is the "signed out or expired" path.
                account = nil
                myPlaylists = []
                dailyTracks = []
                recentTracks = []
                if let slot = session.contentAccountSlot {
                    session.markExpired(slot)
                }
                hasLoadedHome = true
                return
            }
            account = resolved.account
            if let slot = session.contentAccountSlot {
                session.updateProfile(slot: slot, profile: resolved)
            }

            // Sequential rather than concurrent: each failure needs to be told
            // apart, and one of them blanking another's result is exactly the
            // confusing outcome this is meant to avoid.
            do {
                let playlists = try await contentAPI.userPlaylists(userID: resolved.account.userID)
                guard generation == homeGeneration else { return }
                myPlaylists = playlists
            } catch is CancellationError {
                return
            } catch {
                guard generation == homeGeneration else { return }
                if !hasLoadedHome { myPlaylists = [] }
                homeError = error.localizedDescription
                AppLog.log("Online playlists failed: \(error.localizedDescription)")
            }
            do {
                let daily = try await contentAPI.dailyRecommendations()
                guard generation == homeGeneration else { return }
                dailyTracks = daily
            } catch is CancellationError {
                return
            } catch {
                guard generation == homeGeneration else { return }
                if !hasLoadedHome { dailyTracks = [] }
                if homeError == nil {
                    homeError = error.localizedDescription
                }
                AppLog.log("Online daily failed: \(error.localizedDescription)")
            }
            do {
                let recent = try await contentAPI.recentSongs()
                guard generation == homeGeneration else { return }
                recentTracks = recent
            } catch is CancellationError {
                return
            } catch {
                // A recent list is a convenience; an empty one simply hides the
                // section instead of reporting an error over the whole page.
                guard generation == homeGeneration else { return }
                if !hasLoadedHome { recentTracks = [] }
                AppLog.log("Online recent failed: \(error.localizedDescription)")
            }
            guard generation == homeGeneration else { return }
            hasLoadedHome = true
        } catch is CancellationError {
            // The tab was left while the request was in flight. Reporting that
            // as a network failure would show an error the user cannot act on.
            return
        } catch {
            guard generation == homeGeneration else { return }
            // 账号资料本身失败：同样只清冷加载的空壳，已有数据保留避免跳动
            if !hasLoadedHome {
                account = nil
                myPlaylists = []
                dailyTracks = []
                recentTracks = []
            }
            homeError = error.localizedDescription
            AppLog.log("Online home failed: \(error.localizedDescription)")
        }

        // Deliberately last: the shelf must not wait on a second account's
        // verification, and a lapsed membership only matters at the next song.
        await verifyPlaybackAccount()
    }

    /// Drops everything that was computed under a previous identity layout.
    ///
    /// Called from `loadHome`, which is the one entry point every screen goes
    /// through, so switching the content account cannot leave another account's
    /// playlists behind — the caches are keyed by ids that are not unique across
    /// accounts.
    private func syncIdentityIfNeeded() {
        guard observedIdentityEpoch != session.identityEpoch else { return }
        observedIdentityEpoch = session.identityEpoch
        hasLoadedHome = false
        playlistTrackCache.removeAll()
        unplayableTracks.removeAll()
        userDetailCache.removeAll()
        // Search results and lyrics are not account-scoped, but the resolved
        // entitlement is; a stale warning about the old account would be wrong.
        entitlementWarning = nil
        AppLog.log("Online identity changed; caches dropped")
    }

    /// 首页内容货架。逐个接口容错，慢网下也不会互相拖死。
    private func loadShelves(api: NeteaseMusicProvider, generation: Int) async {
        do {
            let value = try await api.homeBanners()
            guard generation == homeGeneration else { return }
            banners = value
        } catch {
            guard generation == homeGeneration else { return }
            if !hasLoadedHome { banners = [] }
            AppLog.log("Online banners failed: \(error.localizedDescription)")
        }
        do {
            let value = try await api.newAlbums()
            guard generation == homeGeneration else { return }
            newAlbums = value
        } catch {
            guard generation == homeGeneration else { return }
            if !hasLoadedHome { newAlbums = [] }
            AppLog.log("Online new albums failed: \(error.localizedDescription)")
        }
        do {
            let value = try await api.toplists()
            guard generation == homeGeneration else { return }
            toplists = value
        } catch {
            guard generation == homeGeneration else { return }
            if !hasLoadedHome { toplists = [] }
            AppLog.log("Online toplists failed: \(error.localizedDescription)")
        }
        do {
            let value = try await api.topArtists()
            guard generation == homeGeneration else { return }
            topArtists = value
        } catch {
            guard generation == homeGeneration else { return }
            if !hasLoadedHome { topArtists = [] }
            AppLog.log("Online top artists failed: \(error.localizedDescription)")
        }
        do {
            let value = try await api.hotPlaylists()
            guard generation == homeGeneration else { return }
            hotPlaylists = value
        } catch {
            guard generation == homeGeneration else { return }
            if !hasLoadedHome { hotPlaylists = [] }
            AppLog.log("Online hot playlists failed: \(error.localizedDescription)")
        }
    }

    /// 分类歌单页按需加载，不放进首页缓存。
    func categoryPlaylists(_ category: String) async throws -> [NeteasePlaylist] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.categoryPlaylists(category: category)
    }

    /// 取网易云动态封面。
    ///
    /// 刻意不依赖用户配置的音源地址：动态封面属于网易云官方公开能力，
    /// 即使这台设备没有配置第三方音源也能请求。在线歌直接用 externalID；
    /// 本地歌先用标题/歌手搜索匹配。
    func dynamicCoverURL(for song: Song) async throws -> URL? {
        try await dynamicCoverURL(
            externalID: song.externalID,
            providerID: song.onlineProviderID,
            isOnline: song.source == .online,
            title: song.title,
            artist: song.displayArtist,
            duration: song.duration
        )
    }

    /// Value-typed variant. The player preloads covers before a `Song` model
    /// can cross an `await`, so this is the safe entry point for background use.
    func dynamicCoverURL(
        externalID: String?,
        providerID: String?,
        isOnline: Bool,
        title: String,
        artist: String,
        duration: TimeInterval
    ) async throws -> URL? {
        let provider = NeteaseMusicProvider(
            baseURL: URL(string: "https://music.163.com") ?? URL(fileURLWithPath: "/"),
            cookie: ""
        )
        if isOnline,
           providerID == "netease",
           let externalID,
           let id = Int(externalID) {
            let url = try await provider.dynamicCoverURL(externalID: String(id))
            if url == nil {
                AppLog.log("Motion cover netease absent by id: \(id)")
            }
            return url
        }

        let query = "\(title) \(artist)"
        let page = try await provider.search(query: query, limit: 20, offset: 0)
        let targetDuration = max(0, duration)
        let matched = page.tracks.first { track in
            titleMatches(track.title, title)
                && artistMatches(track.displayArtist, artist)
                && (targetDuration < 1 || abs(track.duration - targetDuration) <= 3)
        } ?? page.tracks.first { track in
            titleMatches(track.title, title)
                && artistMatches(track.displayArtist, artist)
        }
        guard let matched else {
            AppLog.log("Motion cover netease no search match: \(title) / \(artist)")
            return nil
        }
        let url = try await provider.dynamicCoverURL(externalID: matched.externalID)
        if url == nil {
            AppLog.log("Motion cover netease absent by search match: \(matched.externalID)")
        }
        return url
    }

    private func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
        normalize(lhs) == normalize(rhs)
            || normalize(lhs).contains(normalize(rhs))
            || normalize(rhs).contains(normalize(lhs))
    }

    private func artistMatches(_ lhs: String, _ rhs: String) -> Bool {
        let left = normalize(lhs)
        let right = normalize(rhs)
        guard !left.isEmpty, !right.isEmpty else { return true }
        return left.contains(right) || right.contains(left)
    }

    private func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func albumTracks(_ album: OnlineAlbumSummary) async throws -> [OnlineTrack] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.albumTracks(albumID: album.id)
    }

    func clearHome() {
        // Invalidates anything already in flight; see `loadHome`.
        homeGeneration += 1
        isLoadingHome = false
        hasLoadedHome = false
        account = nil
        myPlaylists = []
        dailyTracks = []
        recentTracks = []
        recommendedPlaylists = []
        banners = []
        newAlbums = []
        toplists = []
        topArtists = []
        hotPlaylists = []
        // Track lists belong to the account that fetched them; a different
        // session can see a different set for the same playlist id.
        playlistTrackCache.removeAll()
        homeError = nil
    }

    /// What the session already knows about a playlist, without a round trip.
    func cachedPlaylistTracks(for playlistID: String) -> [OnlineTrack]? {
        playlistTrackCache[playlistID]
    }

    /// Tracks of an online playlist. Named apart from the `tracks` property so a
    /// call site cannot accidentally read the search results instead.
    ///
    /// Cached for the session: opening the same playlist twice used to fetch the
    /// full track list again, which is a round trip of a few hundred kilobytes
    /// for data that has not changed. The cache is dropped when the account
    /// changes and whenever a track is added to or removed from the playlist.
    func playlistTracks(of playlist: NeteasePlaylist) async throws -> [OnlineTrack] {
        if let cached = playlistTrackCache[playlist.id] {
            return cached
        }
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        let tracks = try await contentAPI.playlistTracks(playlistID: playlist.id)
        playlistTrackCache[playlist.id] = tracks
        return tracks
    }

    /// Writes to the account's own playlist.
    ///
    /// The home is reloaded afterwards because the change invalidates the track
    /// counts shown on the cards — a stale "18 首" next to a playlist the user
    /// just edited reads as though the edit failed.
    func addToPlaylist(_ playlist: NeteasePlaylist, tracks: [OnlineTrack]) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.addTracks(tracks.map(\.externalID), to: playlist.id)
        // The rows are patched rather than dropped: the picker and the detail
        // screen read this cache to show "已在其中", and a cleared entry meant
        // the song looked absent from a playlist it had just been added to.
        if var cached = playlistTrackCache[playlist.id] {
            let known = Set(cached.map(\.externalID))
            cached.append(contentsOf: tracks.filter { !known.contains($0.externalID) })
            playlistTrackCache[playlist.id] = cached
        }
        await loadHome(force: true)
    }

    /// Track ids of a playlist whose rows are already cached this session, or
    /// nil when nothing is known about it.
    func cachedTrackIDs(in playlistID: String) -> Set<String>? {
        guard let tracks = playlistTrackCache[playlistID] else { return nil }
        return Set(tracks.map(\.externalID))
    }

    func removeFromPlaylist(_ playlist: NeteasePlaylist, track: OnlineTrack) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.removeTracks([track.externalID], from: playlist.id)
        playlistTrackCache[playlist.id] = nil
        await loadHome(force: true)
    }

    /// The provider id behind a song, even when the song itself is a local
    /// file.
    ///
    /// Tapping an online track whose recording already exists locally plays the
    /// local copy (the store deliberately does not list the same song twice),
    /// and the resulting `Song` has no `externalID`. That is why comments and
    /// quality controls disappeared for exactly those songs. The id is recovered
    /// from whatever online list has been seen this session.
    func externalID(matching song: Song) -> String? {
        if let externalID = song.externalID, !externalID.isEmpty { return externalID }
        let candidates = tracks + dailyTracks + recentTracks
            + playlistTrackCache.values.flatMap { $0 }
        return candidates.first {
            $0.title == song.title
                && $0.displayArtist == song.artist
                && abs($0.duration - song.duration) < 2
        }?.externalID
    }

    /// Cache for the local→online match used by the comment sheet.
    @ObservationIgnored private var commentTrackCache: [String: String] = [:]
    /// Songs that were searched for and genuinely have no counterpart. Kept
    /// separate from the cache so a miss is not retried on every tap.
    @ObservationIgnored private var commentLookupMisses: Set<String> = []

    /// What a comment lookup produced, so the player can tell "this song has no
    /// thread" (grey the button out) from "the network failed" (try again
    /// later).
    enum CommentLookup: Equatable {
        case track(String)
        /// Searched, and no version of this recording exists online.
        case unavailable
        /// Could not search at all. Not cached: the next tap tries again.
        case failed
    }

    /// The provider id to load comments for, including for a local file.
    ///
    /// `externalID(matching:)` only answers for songs the online lists have
    /// already shown. A local rip never appears there, so it is matched by
    /// searching the provider and keeping the closest row: the same title, the
    /// same artist, and a length within a few seconds. Covers, live cuts and
    /// remixes are rejected — showing somebody else's thread reads as "this
    /// song has 30 comments" for a track that has thousands.
    func commentLookup(for song: Song) async -> CommentLookup {
        if let externalID = externalID(matching: song) { return .track(externalID) }
        let key = Self.commentMatchKey(for: song)
        if let cached = commentTrackCache[key] { return .track(cached) }
        if commentLookupMisses.contains(key) { return .unavailable }
        guard isEnabled, let provider else { return .failed }

        var searched = false
        for query in Self.commentQueries(for: song) {
            do {
                let page = try await provider.search(query: query, limit: 30, offset: 0)
                searched = true
                let ranked = Self.rankedCommentMatches(for: song, in: page.tracks)
                guard let top = ranked.first else { continue }
                // Two plausible rows (a remaster, a compilation re-release) score
                // within a few points of each other. The one people actually
                // listen to owns the thread — checking how many comments each
                // has costs one request per candidate and settles it, which is
                // the difference between "thousands" and "30 comments" on a hit.
                var chosen = top.track
                if ranked.count > 1, top.score - ranked[1].score <= 4,
                   let popular = await mostDiscussed(Array(ranked.prefix(3))) {
                    chosen = popular
                }
                commentTrackCache[key] = chosen.externalID
                AppLog.log("Local '\(song.title)' mapped to online id \(chosen.externalID) ('\(chosen.title)' / '\(chosen.displayArtist)') for comments")
                return .track(chosen.externalID)
            } catch {
                // A failed search is not proof that the song is missing, so it
                // is not remembered as a miss and the button stays tappable.
                AppLog.log("Comment track lookup failed: \(error.localizedDescription)")
                return .failed
            }
        }
        if searched {
            commentLookupMisses.insert(key)
            AppLog.log("No online counterpart for local song '\(song.title)' by '\(song.artist)'")
        }
        return .unavailable
    }

    /// How many comments a track has, or nil when the route refuses.
    private func commentTotal(trackID: String) async -> Int? {
        guard let contentAPI else { return nil }
        guard let page = try? await contentAPI.comments(
            trackID: trackID,
            sort: .hot,
            offset: 0,
            beforeTime: 0
        ) else { return nil }
        return page.total
    }

    /// The candidate with the busiest thread. Ties keep the better-scored row.
    private func mostDiscussed(_ candidates: [(track: OnlineTrack, score: Int)]) async -> OnlineTrack? {
        var best: (track: OnlineTrack, total: Int)?
        for candidate in candidates {
            guard let total = await commentTotal(trackID: candidate.track.externalID) else { continue }
            if let current = best, current.total >= total { continue }
            best = (candidate.track, total)
        }
        return best?.track
    }

    private static func commentMatchKey(for song: Song) -> String {
        "\(song.title)|\(song.artist)|\(Int(song.duration.rounded()))"
    }

    /// Search strings, in the order they are tried. The full title first (it
    /// often carries the original spelling), then the version without its
    /// bracketed tail, which is what the online copy is usually called.
    private static func commentQueries(for song: Song) -> [String] {
        let full = "\(song.title) \(song.artist)"
        let short = "\(strippedTitle(song.title)) \(song.artist)"
        var seen = Set<String>()
        return [full, short]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The rows that could be the same recording, best first.
    ///
    /// Title is required (a full match scores higher than a match without the
    /// bracketed tail, so "Blinding Lights" prefers the album cut over a remix
    /// that merely shares the stem). The artist must match when both sides
    /// carry one, and the length must be within twelve seconds. Album and an
    /// exact length then add weight, and the provider's own order breaks ties —
    /// its first hit is the canonical upload.
    private static func rankedCommentMatches(
        for song: Song,
        in tracks: [OnlineTrack]
    ) -> [(track: OnlineTrack, score: Int)] {
        let fullTitle = normalizedSongText(song.title)
        guard !fullTitle.isEmpty else { return [] }
        let shortTitle = normalizedSongText(strippedTitle(song.title))
        let artist = normalizedSongText(song.artist)
        let album = normalizedSongText(song.album)

        var ranked: [(track: OnlineTrack, score: Int, order: Int)] = []
        for (order, track) in tracks.enumerated() {
            let titleScore: Int
            if normalizedSongText(track.title) == fullTitle {
                titleScore = 10
            } else if !shortTitle.isEmpty,
                      normalizedSongText(strippedTitle(track.title)) == shortTitle {
                titleScore = 4
            } else {
                continue
            }

            let trackArtist = normalizedSongText(track.displayArtist)
            if !artist.isEmpty, !trackArtist.isEmpty,
               !(trackArtist.contains(artist) || artist.contains(trackArtist)) {
                continue
            }

            let delta = abs(track.duration - song.duration)
            let durationScore: Int
            if delta <= 2 {
                durationScore = 5
            } else if delta <= 5 {
                durationScore = 2
            } else if delta <= 12 {
                durationScore = 0
            } else {
                continue
            }

            var score = titleScore + durationScore
            if !artist.isEmpty, trackArtist == artist { score += 6 }
            if !album.isEmpty, normalizedSongText(track.displayAlbum) == album { score += 4 }
            guard score >= 6 else { continue }
            ranked.append((track, score, order))
        }

        return ranked
            .sorted {
                $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score
            }
            .map { (track: $0.track, score: $0.score) }
    }

    /// Lower-cased and whitespace-free, for comparisons only.
    private static func normalizedSongText(_ text: String) -> String {
        text.lowercased()
            .folding(options: [.diacriticInsensitive], locale: Locale(identifier: "zh_CN"))
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }

    /// The title without its bracketed tail: "夜曲 (Live)" → "夜曲".
    private static func strippedTitle(_ text: String) -> String {
        guard let cut = text.firstIndex(where: { $0 == "(" || $0 == "（" || $0 == "[" || $0 == "【" }) else {
            return text
        }
        return String(text[..<cut])
    }

    /// The account's 我喜欢的音乐, when the server listed it.
    var likedPlaylist: NeteasePlaylist? {
        myPlaylists.first(where: \.isLikedSongs)
    }

    /// Likes or unlikes a track.
    ///
    /// Separate from `addToPlaylist` because 我喜欢的音乐 is not writable through
    /// the playlist endpoint at all — the request is refused. The like route is
    /// the only one that works, and it is also what the official client calls,
    /// so the change shows up there immediately.
    func setLiked(_ liked: Bool, track: OnlineTrack) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.setLiked(liked, externalID: track.externalID)
        // The liked list is read through the ordinary playlist route, so the
        // rows cached for it are now out of date.
        if let likedPlaylist {
            playlistTrackCache[likedPlaylist.id] = nil
        }
        AppLog.log("Online like=\(liked) id=\(track.externalID)")
    }

    /// The content account's liked tracks with full metadata, for the pull half
    /// of favorite sync. Push half is `setLiked`; this reads what another device
    /// wrote into the cloud so the local favorites list can be merged with it.
    ///
    /// `nil` on any failure (not signed in, offline, endpoint changed): a pull
    /// that cannot run must not look like an empty likes list, which would be
    /// mistaken for "unlike everything locally".
    func fetchOnlineLikedTracks() async -> [OnlineTrack]? {
        guard isEnabled, let api = contentAPI else { return nil }
        do {
            let profile = try await api.accountProfile()
            guard let userID = profile?.account.userID, userID > 0 else { return nil }

            // 用户在「我喜欢的音乐」详情页看到的顺序，来自 playlist detail 的
            // tracks 数组。同步必须复用**同一个接口**（以及同一份会话缓存），
            // 否则 /song/like/get 的 ids 顺序与页面不一致，本地无论怎么排
            // 都复现不了屏幕上那个顺序——这正是「在线对、同步乱」的根因。
            if likedPlaylist == nil,
               let playlists = try? await api.userPlaylists(userID: userID),
               !playlists.isEmpty {
                myPlaylists = playlists
            }
            if let liked = likedPlaylist,
               let tracks = try? await playlistTracks(of: liked),
               !tracks.isEmpty {
                AppLog.log(
                    "Online liked source=playlist detail, count=\(tracks.count), first=\(tracks.prefix(6).map(\.title).joined(separator: " | "))"
                )
                return tracks
            }

            // 兜底：歌单详情不可用时退回 like/get + 详情接口。
            let ids = try await api.likedTrackIDs(userID: userID)
            guard !ids.isEmpty else { return [] }
            // Detail lookups are chunked: one request with a thousand ids has
            // been seen failing on the mirror, the same list in slices passes.
            var tracks: [OnlineTrack] = []
            var index = ids.startIndex
            while index < ids.endIndex {
                let end = ids.index(index, offsetBy: 200, limitedBy: ids.endIndex) ?? ids.endIndex
                let chunk = Array(ids[index..<end])
                // 详情接口不保证按请求顺序返回，而 ids 的顺序正是网易云
                // “我喜欢的音乐”的收藏顺序。这里按 chunk 重排，才能让
                // 喜爱页的「最近收藏」复现云端顺序。
                let detailed = try await api.trackDetails(externalIDs: chunk)
                var byID: [String: OnlineTrack] = [:]
                for track in detailed { byID[track.externalID] = track }
                for id in chunk {
                    if let track = byID[id] { tracks.append(track) }
                }
                index = end
            }
            AppLog.log(
                "Online liked source=like/get fallback, count=\(tracks.count), first=\(tracks.prefix(6).map(\.title).joined(separator: " | "))"
            )
            return tracks
        } catch {
            AppLog.log("Fetching online liked tracks failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Creates an empty playlist on the account and returns it.
    @discardableResult
    func createPlaylist(named rawName: String) async throws -> NeteasePlaylist {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw OnlineMusicError.emptyPlaylistName }
        let id = try await contentAPI.createPlaylist(name: String(name.prefix(40)))
        // The card grid is the only confirmation the user gets, so the shelf is
        // reloaded before the new playlist is reported back.
        await loadHome(force: true)
        if let created = myPlaylists.first(where: { $0.id == id }) {
            return created
        }
        return NeteasePlaylist(
            id: id,
            name: name,
            coverURL: nil,
            trackCount: 0,
            creatorID: account?.userID ?? 0,
            isOwned: true
        )
    }

    /// 收藏一个推荐歌单（长按菜单里的"收藏歌单"触发）。
    ///
    /// Two steps, deliberately without any local animation state: the
    /// playlist is collected on the account, then 我的歌单 is reloaded so the
    /// collected playlist appears at the newest position — after 我的喜欢 and
    /// the account's own playlists, which is where the server lists collected
    /// ones. The 推荐歌单 shelf is left untouched: the collected card stays and
    /// no replacement is fetched — the refill animation was pure jank on this
    /// screen and bought nothing.
    func subscribeRecommendedPlaylist(_ playlist: NeteasePlaylist) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.subscribePlaylist(id: playlist.id, subscribe: true)

        // The subscribed playlist is listed by the server right after the
        // account's own playlists, so a plain reload puts it in the newest
        // position without any local sorting.
        if let userID = account?.userID {
            myPlaylists = (try? await contentAPI.userPlaylists(userID: userID)) ?? myPlaylists
        }
    }

    /// 取消收藏一个已收藏的歌单（长按"我的歌单"里的收藏卡触发）。
    ///
    /// Only meaningful for collected playlists: the account's own playlists
    /// (including 我的喜欢) cannot be un-collected, and the view only offers
    /// this entry when `isOwned` is false.
    func unsubscribePlaylist(_ playlist: NeteasePlaylist) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.subscribePlaylist(id: playlist.id, subscribe: false)
        if let userID = account?.userID {
            myPlaylists = (try? await contentAPI.userPlaylists(userID: userID)) ?? myPlaylists
        }
    }

    /// 删除账号自己的在线歌单。只有自己的非“我喜欢的”歌单可以删。
    func deletePlaylist(_ playlist: NeteasePlaylist) async throws {
        guard playlist.isOwned, !playlist.isLikedSongs else {
            throw OnlineMusicError.providerRejected(502)
        }
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.deletePlaylist(id: playlist.id)
        if let userID = account?.userID {
            myPlaylists = (try? await contentAPI.userPlaylists(userID: userID)) ?? myPlaylists
        }
    }

    // MARK: - 账号管理

    /// Adds (or re-authenticates) an account from a login cookie.
    ///
    /// The profile is resolved *before* the record is stored, so a cookie that
    /// does not work cannot enter the list as a nameless entry the user then has
    /// to hunt down. Deduplication by provider uid happens in the session, which
    /// is what makes re-logging into an existing account update it in place
    /// instead of adding a second copy — and what preserves its role.
    @discardableResult
    func addAccount(cookie: String, role: OnlineAccountRole) async throws -> OnlineAccount {
        guard let baseURL = configuredBaseURL else { throw OnlineMusicError.notConfigured }
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OnlineMusicError.notLoggedIn }

        // A record migrated from the single-account era starts with no uid, and
        // deduplication is by uid. Filling it in first is what stops "log in
        // again after upgrading" from producing two records for one account.
        for placeholder in session.accounts where placeholder.userID == 0 {
            let stored = session.cookie(for: placeholder.slot)
            guard !stored.isEmpty, let provider = makeProvider(cookie: stored),
                  let profile = try? await provider.accountProfile() else {
                continue
            }
            session.updateProfile(slot: placeholder.slot, profile: profile)
        }

        let probe = NeteaseMusicProvider(baseURL: baseURL, cookie: trimmed)
        guard let profile = try await probe.accountProfile() else {
            throw OnlineMusicError.notLoggedIn
        }
        guard let record = session.register(cookie: trimmed, profile: profile, role: role) else {
            throw OnlineMusicError.notLoggedIn
        }
        invalidateIdentityCaches()
        AppLog.log(
            "Online account ready as \(role.rawValue): \(record.displayName) "
                + "(member=\(record.isMemberEntitled))"
        )
        // The sheet is about to close onto a screen that is already on screen,
        // so its `.task` will not run again. Reloading here is what makes the
        // shelf underneath belong to the account that was just added.
        Task { @MainActor in await loadHome(force: true) }
        return record
    }

    /// Adopts the accounts carried by a settings file.
    ///
    /// Best effort per account: a file exported months ago can hold a cookie
    /// that has since expired, and one dead account must not stop the rest from
    /// being restored. The roles recorded in the file are applied *after* the
    /// registrations, because registering only claims a role that is currently
    /// free — restoring "content = A, playback = B" in file order would
    /// otherwise depend on which account happened to be first.
    @discardableResult
    func adoptImportedAccounts(_ portable: [PortableOnlineAccount]) async -> Int {
        guard !portable.isEmpty else { return 0 }
        var restored: [(account: OnlineAccount, item: PortableOnlineAccount)] = []
        for item in portable {
            let role: OnlineAccountRole = item.isContent ? .content : (item.isPlayback ? .playback : .content)
            do {
                let record = try await addAccount(cookie: item.cookie, role: role)
                restored.append((record, item))
            } catch {
                AppLog.log("Imported online account rejected: \(error.localizedDescription)")
            }
        }
        guard !restored.isEmpty else { return 0 }
        if let content = restored.first(where: { $0.item.isContent }) {
            session.setContentAccount(content.account.slot)
        }
        if let playback = restored.first(where: { $0.item.isPlayback }) {
            session.setPlaybackAccount(playback.account.slot)
        }
        invalidateIdentityCaches()
        await loadHome(force: true)
        return restored.count
    }

    func removeAccount(_ target: OnlineAccount) {
        session.remove(target.slot)
        invalidateIdentityCaches()
        Task { @MainActor in await loadHome(force: true) }
    }

    /// Points one of the two roles at an account, or clears it with `nil`.
    ///
    /// Changing the layout invalidates the home rather than patching it: the
    /// content account's shelves and the streaming account's entitlement are
    /// both different now, and a partial refresh would show one account's
    /// playlists next to another account's permission.
    func setAccount(_ target: OnlineAccount?, for role: OnlineAccountRole) {
        switch role {
        case .content: session.setContentAccount(target?.slot)
        case .playback: session.setPlaybackAccount(target?.slot)
        }
        invalidateIdentityCaches()
        Task { @MainActor in await loadHome(force: true) }
    }

    func signOutAllAccounts() async {
        await session.signOutAll()
        invalidateIdentityCaches()
        account = nil
        homeError = nil
    }

    private func invalidateIdentityCaches() {
        clear()
        clearHome()
        unplayableTracks.removeAll()
        entitlementWarning = nil
    }

    // MARK: - 自检

    /// Walks the four calls the feature depends on and reports what each one
    /// actually answered.
    ///
    /// This exists because an online source fails in ways that all look the same
    /// from the outside: the region blocks the endpoint, the platform wants an
    /// encrypted request, the cookie is stale, the CDN refuses the scheme. A
    /// plain search box cannot tell those apart, and neither can a reader of the
    /// code. Returning the real outcome of each step is what makes a remote
    /// report actionable instead of "在线播放不了".
    func runSelfCheck() async -> String {
        guard let provider else {
            return "在线搜索未开启，或音源地址不是有效的 https 地址。"
        }
        var lines: [String] = []
        lines.append("音源：\(provider.displayName)")
        lines.append("地址：\(settings.onlineAPIBaseURL)")
        lines.append("账号：\(session.isLoggedIn ? "已登录" : "未登录")")
        let contentAccount = session.contentAccount
        let playbackAccount = session.playbackAccount
        lines.append(
            "内容账号：\(contentAccount?.displayName ?? "未登录")"
                + (contentAccount.map { " · \($0.membershipSummary)" } ?? "")
        )
        if let playbackAccount, playbackAccount.slot != contentAccount?.slot {
            lines.append(
                "权益账号：\(playbackAccount.displayName) · \(playbackAccount.membershipSummary)"
                    + (playbackAccount.isMemberEntitled ? " · 可用于取流" : " · 当前不可用于取流")
            )
        } else {
            lines.append("权益账号：与内容账号相同（未启用权益共享）")
        }

        // The signed routes are checked first: they are the ones that fail with
        // a bare code, and a code is only actionable when labelled.
        if session.isLoggedIn, let contentAPI {
            do {
                if let resolved = try await contentAPI.accountProfile() {
                    lines.append(
                        "账号信息：\(resolved.account.displayName)（uid \(resolved.account.userID)）"
                    )
                    do {
                        let playlists = try await contentAPI.userPlaylists(
                            userID: resolved.account.userID
                        )
                        lines.append("我的歌单：正常，\(playlists.count) 个")
                    } catch {
                        lines.append("我的歌单：失败 · \(error.localizedDescription)")
                    }
                    do {
                        let daily = try await contentAPI.dailyRecommendations()
                        lines.append("每日推荐：正常，\(daily.count) 首")
                    } catch {
                        lines.append("每日推荐：失败 · \(error.localizedDescription)")
                    }
                } else {
                    lines.append("账号信息：cookie 已失效，需要重新登录")
                }
            } catch {
                lines.append("账号信息：失败 · \(error.localizedDescription)")
            }
        } else if !session.isLoggedIn {
            lines.append("歌单 / 推荐：未登录，不可用")
        }

        do {
            let page = try await provider.search(query: "周杰伦", limit: 3, offset: 0)
            lines.append("搜索：正常，返回 \(page.tracks.count) 首")
            guard let first = page.tracks.first else {
                lines.append("搜索：返回了 0 条，接口可通但结果为空")
                return lines.joined(separator: "\n")
            }
            lines.append("示例：\(first.title) — \(first.displayArtist)")

            do {
                // Reported through the same walk playback uses, so the check
                // answers the question that actually matters: "will this song
                // play in full, and with whose account?"
                if let playbackAPI {
                    let attempt = try await playbackAPI.resolveStream(for: first)
                    if let stream = attempt.resolution {
                        lines.append(
                            "取流：\(stream.quality)"
                                + (stream.isPreview
                                    ? " · 仅试听 \(stream.previewSeconds ?? 30) 秒"
                                    : " · 完整")
                        )
                    } else if let restriction = attempt.restriction {
                        lines.append(
                            "取流：受限 · \(error(for: restriction).localizedDescription)"
                        )
                    } else {
                        lines.append("取流：没有得到可用地址")
                    }
                } else {
                    lines.append("取流：音源未配置")
                }
            } catch {
                lines.append("取流：失败 · \(error.localizedDescription)")
            }

            do {
                let payload = try await provider.lyrics(for: first)
                let hasLyrics = !(payload?.isEmpty ?? true)
                lines.append("歌词：\(hasLyrics ? "正常" : "该曲无歌词")")
            } catch {
                lines.append("歌词：失败 · \(error.localizedDescription)")
            }
        } catch {
            lines.append("搜索：失败 · \(error.localizedDescription)")
            lines.append("提示：搜不到且提示解析失败时，接口可能需要加密请求，或该地区不可用。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 封面
    /// Downloads a cover so it can be stored with the song.
    ///
    /// The app's artwork cache is keyed by stored `Data` (or a media-library
    /// id), so an online song has to own its cover bytes — an `https` URL alone
    /// would not survive the existing artwork pipeline.
    func artworkData(for track: OnlineTrack) async -> Data? {
        guard let url = track.artworkURL else { return nil }
        return await artworkData(forURL: url)
    }

    /// 心动模式曲源：按曲源 id 取相似歌曲。仅内容账号可用；失败抛给调用方
    /// 由它决定降级行为。
    /// 按 provider id 取一首在线歌。Banner/活动页跳转用。
    func track(externalID: String) async throws -> OnlineTrack? {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.trackDetails(externalIDs: [externalID]).first
    }

    func similarTracks(externalID: String) async throws -> [OnlineTrack] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.similarTracks(externalID: externalID)
    }

    /// 相似歌曲的曲源 id：在线歌直接取 externalID；本地歌走评论那套搜索匹配
    /// （同标题/歌手/时长，带缓存）。找不到在线对应版本时返回 nil——这种歌
    /// 没有可生长的曲源，跳过即可。
    func similarSourceExternalID(for song: Song) async -> String? {
        if let externalID = song.externalID, !externalID.isEmpty { return externalID }
        if case .track(let id) = await commentLookup(for: song) { return id }
        return nil
    }

    /// Downloads a cover by URL.
    ///
    /// The player needs this: a song in an online queue is a `Song` row, not an
    /// `OnlineTrack`, so the only handle it has on the picture is the address
    /// stored on the row. Without this the queue showed one cover — the song
    /// that was tapped — and a blank square for every other track.
    func artworkData(forURL url: URL) async -> Data? {
        let key = url.absoluteString
        if let cached = artworkCache[key] { return cached }
        // Disk first, then the network. The file cache is what makes a cover
        // instant on the next launch, and it is shared with the player and the
        // queue rather than duplicated per screen.
        guard let data = await CoverDiskCache.dataOrFetch(for: url) else { return nil }
        guard data.count <= 4 * 1024 * 1024, Self.looksLikeImage(data) else {
            // A redirect to an error page would otherwise sit in the cache as a
            // permanent "cover".
            await CoverDiskCache.remove(for: url)
            return nil
        }
        artworkCache[key] = data
        return data
    }

    /// True when the bytes start a container ImageIO recognises.
    private static func looksLikeImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }
}
