import SwiftData
import SwiftUI
import UIKit

/// One online row, shared by search results, daily recommendations and playlist
/// tracks: the three places differ only in what the caller does on tap.
struct OnlineTrackRow: View {
    let track: OnlineTrack
    let isAdded: Bool
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: LayoutMetrics.songRowSpacing) {
            RemoteArtwork(url: track.artworkURL, side: LayoutMetrics.songRowArtworkSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(Ty.rowTitle)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(Ty.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Sp.s)
            Text(track.durationText)
                .font(Ty.numeric)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, Sp.gutter)
        .padding(.vertical, Sp.s + 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(track.title)，\(track.displayArtist)")
        .accessibilityHint(isAdded ? "已在资料库中，轻点播放" : "轻点加入资料库并播放")
    }

    private var subtitle: String {
        track.displayAlbum == "未知专辑"
            ? track.displayArtist
            : "\(track.displayArtist) · \(track.displayAlbum)"
    }
}

/// A cover that only exists as a URL.
///
/// `ArtworkView` needs a `Song`, and a search result deliberately is not one: it
/// becomes a `Song` only if the user keeps it. `AsyncImage` is enough here — the
/// rows are transient and the CDN sends long-lived cache headers, so scrolling
/// back up does not re-download.
struct RemoteArtwork: View {
    let url: URL?
    let side: CGFloat
    var cornerRadius: CGFloat = Rd.chip

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .secondarySystemFill))
            .frame(width: side, height: side)
            .overlay { RemoteImage(url: url, requestSide: Int(side * 3)) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// The same cover, sized by its container and kept square.
///
/// Used by the card grids, where the column decides the width and a fixed side
/// would either overflow a narrow phone or float in the middle of a wide iPad.
struct RemoteArtworkFill: View {
    let url: URL?
    var cornerRadius: CGFloat = Rd.card
    var symbolSize: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .secondarySystemFill))
            .aspectRatio(1, contentMode: .fit)
            // A card is the width of a column, so one size covers both phone and
            // iPad; 400 is the sweet spot between sharpness and bytes.
            .overlay { RemoteImage(url: url, symbolSize: symbolSize, requestSide: 400) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Decoded covers for the rows, and the downloader behind them.
///
/// Deliberately **not** an actor and not `@MainActor`: decoding has to happen off
/// the main thread. Every cover used to be decoded inside a main-actor method, so
/// scrolling a list of results spent its time in `UIImage(data:)` — tens of
/// milliseconds per image, several images per screen. `NSCache` is thread-safe
/// and a lazily initialised `static let` needs no lock, so a plain type is both
/// correct and cheaper than hopping actors per image.
enum RemoteCoverLoader {
    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 240
        return cache
    }()

    /// Bumped so an in-flight download for a URL that is needed again is shared
    /// instead of started twice.
    private static let lock = NSLock()
    private static var inFlight: [NSURL: Task<UIImage?, Never>] = [:]

    static func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func fetch(_ url: URL) async -> UIImage? {
        let key = url as NSURL
        if let hit = cache.object(forKey: key) { return hit }

        lock.lock()
        let running = inFlight[key]
        lock.unlock()
        if let running { return await running.value }

        let task = Task.detached(priority: .utility) { () -> UIImage? in
            // Bytes come from the shared disk cache, so a cover survives a restart
            // and is shared with the player and the queue.
            guard let data = await CoverDiskCache.dataOrFetch(for: url) else { return nil }
            return UIImage(data: data)
        }

        lock.lock()
        inFlight[key] = task
        lock.unlock()

        let image = await task.value

        lock.lock()
        inFlight[key] = nil
        lock.unlock()

        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    /// Drops an entry that turned out to be the wrong picture.
    static func forget(_ url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }
}

/// A CDN-sized version of a cover URL.
///
/// NetEase's image service resizes on request (`?param=200y200`), and the default
/// rendition is the full-resolution upload — a few hundred kilobytes per row for
/// something drawn at 52 points. Asking for the size actually needed is the single
/// biggest reason a list of covers appears quickly.
private extension URL {
    func coverSized(_ side: Int) -> URL {
        guard host?.contains("126.net") == true || host?.contains("127.net") == true else {
            return self
        }
        let text = absoluteString
        guard !text.contains("param=") else { return self }
        let joined = text + (text.contains("?") ? "&" : "?") + "param=\(side)y\(side)"
        return URL(string: joined) ?? self
    }
}

/// Remote image with a music-note placeholder, shared by the two shapes above.
struct RemoteImage: View {
    let url: URL?
    var symbolSize: CGFloat = 16
    /// Longest edge to ask the CDN for. Roughly three times the drawn size, so it
    /// stays sharp on a retina screen without downloading the original.
    var requestSide: Int = 200

    @State private var image: UIImage?

    private var requestURL: URL? {
        url?.coverSized(requestSide)
    }

    private var shown: UIImage? {
        if let image { return image }
        guard let requestURL else { return nil }
        return RemoteCoverLoader.cached(requestURL)
    }

    var body: some View {
        Group {
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        // Keyed on the url: a recycled row asked to show a different cover must
        // not keep drawing the previous one while the new bytes arrive.
        .task(id: requestURL) {
            guard let requestURL, RemoteCoverLoader.cached(requestURL) == nil else { return }
            image = await RemoteCoverLoader.fetch(requestURL)
        }
    }

    private var placeholder: some View {
        Image(systemName: "music.note")
            .font(.system(size: symbolSize))
            .foregroundStyle(.secondary)
    }
}

/// Turns provider rows into library songs, in one place.
///
/// Both screens that can start playback need the same three steps: reuse the row
/// that already exists, add the ones that do not, and answer in the provider's
/// order. Duplicating that is how two screens end up deduping differently — one
/// of them silently queueing only the rows it just created.
@MainActor
enum OnlinePlayback {
    /// Resolves provider rows into library rows, inserting what is missing.
    ///
    /// `fetchArtwork` decides whether covers are downloaded here. Queueing a
    /// long playlist must not fire one image request per track before the first
    /// note plays; a song's cover arrives when it starts playing instead.
    static func resolve(
        _ tracks: [OnlineTrack],
        service: OnlineMusicService,
        library: LibraryStore,
        existing: [Song],
        fetchArtwork: Bool = true,
        announce: Bool = false
    ) async -> [Song] {
        guard !tracks.isEmpty else { return [] }
        let wanted = Set(tracks.map(\.externalID))
        var byExternalID: [String: Song] = [:]
        for song in existing where song.source == .online {
            if let externalID = song.externalID, wanted.contains(externalID) {
                byExternalID[externalID] = song
            }
        }

        let missing = tracks.filter { byExternalID[$0.externalID] == nil }
        if !missing.isEmpty {
            let added = await library.addOnlineSongs(
                missing,
                announce: announce,
                fetchArtwork: fetchArtwork
            ) { track in
                await service.artworkData(for: track)
            }
            for song in added {
                if let externalID = song.externalID {
                    byExternalID[externalID] = song
                }
            }
        }

        // 封面地址以当前列表/搜索结果为准：旧行里存的可能是第一次从歌单/收藏
        // 加入时写入的另一张图（专辑封面 vs 搜索结果展示的歌曲封面），只在
        // nil 时回填会让播放页与列表显示两张不同的封面。地址变了就更新，并
        // 清掉旧 `artworkData`（renderImage 优先读它），让锁屏/播放页按新
        // 地址重取全分辨率封面。
        var pendingArtworkWrites = false
        for track in tracks {
            guard let url = track.artworkURL?.absoluteString,
                  let song = byExternalID[track.externalID] else { continue }
            guard song.onlineArtworkURL != url else { continue }
            song.onlineArtworkURL = url
            song.artworkData = nil
            pendingArtworkWrites = true
            // 版本号递增并清掉旧缓存条目：否则 2048 的旧封面还挂在同一个
            // artworkKey 下，锁屏/播放页继续显示换地址前的图。
            ArtworkImageCache.shared.remove(songID: song.id)
        }
        if fetchArtwork {
            // Written without saving, then committed once: a row-per-save loop
            // wrote the whole store for every cover.
            for track in tracks {
                guard track.artworkURL != nil,
                      let song = byExternalID[track.externalID],
                      song.artworkData == nil else { continue }
                if let data = await service.artworkData(for: track) {
                    await library.storeArtwork(data, for: song, save: false)
                    pendingArtworkWrites = true
                }
            }
        }
        if pendingArtworkWrites {
            library.persistArtworkChanges()
        }

        // Provider order, not insertion order: the queue a user gets from a
        // playlist must be in the playlist's order.
        return tracks.compactMap { byExternalID[$0.externalID] }
    }

    /// Puts the queue's covers on disk before they are needed.
    ///
    /// Twenty addresses, no decoding and — the point — **no database writes**. The
    /// previous version stored each cover on its `Song` row, and every one of those
    /// writes invalidated the visible list and re-rendered every row: thirty of
    /// them back to back is the ten seconds of stutter that began the moment a
    /// song started. Writing files instead leaves the lists alone, and the player,
    /// the queue and the mini player all read from the same files.
    private static func warmQueueCovers(for queue: [Song]) {
        let urls = queue
            .compactMap { $0.onlineArtworkURL }
            .compactMap { URL(string: $0) }
        guard !urls.isEmpty else { return }
        Task(priority: .utility) {
            // Let the stream resolve and start first: the audio request should
            // not queue behind twenty images.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            for url in urls.prefix(20) {
                _ = await CoverDiskCache.dataOrFetch(for: url)
                await Task.yield()
            }
        }
    }

    /// Likes or unlikes a track, reporting the outcome.
    ///
    /// 我喜欢的音乐 cannot be written to through the playlist route at all, so
    /// this is the only path that can put a song into it — which is why the
    /// menu item exists in every online list rather than only in the picker.
    static func setLiked(
        _ liked: Bool,
        track: OnlineTrack,
        service: OnlineMusicService,
        library: LibraryStore
    ) async {
        do {
            try await service.setLiked(liked, track: track)
            // The cloud is only half of the state: the library row is what the
            // favourites list and every heart in the UI read, and it has to
            // move with the menu entry that was just tapped.
            library.applyOnlineLike(liked, externalID: track.externalID)
            library.notify(liked ? "已收藏到「我喜欢的音乐」" : "已取消收藏")
        } catch {
            // 本地行的状态不动（错误框本身就是"没成功"的说明），但这次写要进
            // 补投队列，网络恢复后由下一次拉取带上去。
            service.queuePendingLike(externalID: track.externalID, liked: liked)
            library.errorPresentation = AppErrorPresentation(
                title: liked ? "收藏失败" : "取消收藏失败",
                message: error.localizedDescription
            )
        }
    }

    /// Starts one track with the whole list as the queue.
    ///
    /// Tapping a row used to play exactly that row, so the queue held one song
    /// and "next" did nothing. Everything visible in the list belongs in the
    /// queue, in the order it is shown.
    ///
    /// Nothing here waits for a network response. It used to: the tapped song's
    /// cover was downloaded before playback began, while a single global "busy"
    /// flag made every other tap do nothing. On a slow cover CDN that flag stayed
    /// set for up to a minute, which is exactly "I tapped a song and then nothing
    /// was clickable". The cover now arrives while the song plays.
    static func play(
        _ track: OnlineTrack,
        from tracks: [OnlineTrack],
        title: String,
        service: OnlineMusicService,
        library: LibraryStore,
        player: AudioPlayerService,
        existing: [Song]
    ) async {
        let queueTracks = tracks.contains(where: { $0.externalID == track.externalID })
            ? tracks
            : [track]
        let queue = await resolve(
            queueTracks,
            service: service,
            library: library,
            existing: existing,
            fetchArtwork: false
        )
        if let index = queue.firstIndex(where: { $0.externalID == track.externalID }) {
            player.play(song: queue[index], in: queue, title: title)
            warmQueueCovers(for: queue)
            return
        }

        // The track was not resolved, which happens when a local copy of the
        // same recording already exists: the store skips the online row on
        // purpose so the song is not listed twice. Playing that copy is what the
        // user meant — the alternative, which is what used to happen, was to do
        // nothing at all with no message.
        if let local = existing.first(where: {
            $0.title == track.title
                && $0.artist == track.displayArtist
                && abs($0.duration - track.duration) < 2
        }) {
            AppLog.log("Online track matched a local copy; playing that instead: \(track.title)")
            syncArtwork(from: track, onto: local, library: library)
            player.play(song: local, in: [local] + queue, title: title)
            return
        }
        AppLog.log("Online track could not be resolved, nothing played: \(track.title)")
        library.errorPresentation = AppErrorPresentation(
            title: "无法播放这首歌",
            message: "这首歌暂时没有进入播放队列，请稍后重试。"
        )
    }

    /// 搜索关键词结果里点一行：把这首歌**插进当前队列**并立即播放，不把整页
    /// 搜索结果设为新队列——播完这首后继续原来的队列（例如正在听的收藏）。
    ///
    /// 只给搜索关键词结果用。推荐、歌单、歌手页等整列表入口仍走
    /// `play(_:from:title:...)`，那里整个列表就是要替换的新队列。
    static func playInserting(
        _ track: OnlineTrack,
        title: String,
        service: OnlineMusicService,
        library: LibraryStore,
        player: AudioPlayerService,
        existing: [Song]
    ) async {
        let resolved = await resolve(
            [track],
            service: service,
            library: library,
            existing: existing,
            fetchArtwork: false
        )
        if let song = resolved.first {
            player.playInserting(song: song, title: title)
            return
        }
        // 与 `play` 相同的兜底：本地已有同一首录音时播本地那份。
        if let local = existing.first(where: {
            $0.title == track.title
                && $0.artist == track.displayArtist
                && abs($0.duration - track.duration) < 2
        }) {
            AppLog.log("Online track matched a local copy; inserting that instead: \(track.title)")
            syncArtwork(from: track, onto: local, library: library)
            player.playInserting(song: local, title: title)
            return
        }
        AppLog.log("Online track could not be resolved, nothing played: \(track.title)")
        library.errorPresentation = AppErrorPresentation(
            title: "无法播放这首歌",
            message: "这首歌暂时没有进入播放队列，请稍后重试。"
        )
    }

    /// 本地拷贝兜底时的封面同步：资料库歌曲的封面来自系统专辑图，搜索行
    /// 显示的是这首歌自己的封面，两者经常不同。把搜索结果的封面地址挂到
    /// 歌行上（`renderImage` 里 onlineArtworkURL 优先于 mediaLibraryID 取图），
    /// 并清掉旧缓存，播放页/锁屏按新地址重取全分辨率。
    private static func syncArtwork(from track: OnlineTrack, onto song: Song, library: LibraryStore) {
        guard let url = track.artworkURL?.absoluteString,
              song.onlineArtworkURL != url else { return }
        song.onlineArtworkURL = url
        song.artworkData = nil
        ArtworkImageCache.shared.remove(songID: song.id)
        library.persistArtworkChanges()
    }
}
