import Foundation
import SwiftData

enum SongSource: String, Codable, CaseIterable {
    case imported
    case mediaLibrary
    /// A song that lives on an online provider. It owns no audio file: the
    /// stream URL is resolved again on every playback because the provider's
    /// links are signed and expire.
    case online
}

extension Notification.Name {
    static let favoriteStateDidChange = Notification.Name("sylara.ios.favoriteStateDidChange")
    static let favoriteChangedSongIDsKey = "songIDs"
}

@Model
final class Song {
    @Attribute(.unique) var id: UUID
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var sourceRaw: String
    var localPath: String?
    var mediaLibraryID: String?
    /// The provider's own id for an online song ("1234567" for NetEase).
    ///
    /// This, not the title/artist pair, is what identifies the song: the same
    /// track is spelled differently by the provider and by a local file's tags,
    /// so `matchKey` alone would let a duplicate in on every re-search.
    var externalID: String?
    /// Which provider `externalID` belongs to. Stored rather than assumed, so a
    /// second source can be added without migrating existing rows.
    var onlineProviderID: String?
    /// Where this song's cover lives on the provider's CDN.
    ///
    /// Stored because the cover can only be downloaded while a `OnlineTrack` is
    /// in hand, and a queued song has no track any more — only a row. Without
    /// this, every song in an online queue showed a blank cover except the one
    /// that was tapped, because that was the only one whose download ran.
    var onlineArtworkURL: String?
    var dateAdded: Date
    /// The audio file's own timestamp, read once when the song is imported.
    ///
    /// This drives the "recently added" sort. It is deliberately *not* touched
    /// by maintenance passes such as tag repair or artwork backfill: those
    /// overwrote it in earlier versions, which shuffled the library every time
    /// the background sweeps ran.
    var modifiedAt: Date?
    /// When the stored tags were verified against the file, so the background
    /// tag check runs once per song.
    var metadataCheckedAt: Date?
    var isFavorite: Bool
    /// 最近一次被收藏的时间。喜爱页的「最近收藏」排序读它；没有值（旧数据、
    /// 或从未收藏过）时回落到 `dateAdded`。取消收藏即清空。
    var favoritedAt: Date?
    /// 网易云「我喜欢的音乐」里的列表位置（0 = 最前/最新）。
    ///
    /// 顺序信息与收藏时间彻底分开：本地收藏/取消收藏只改 `favoritedAt`，不会
    /// 碰这个字段，所以不会再把云端顺序踢乱。拉取云端喜欢列表时写入，本地
    /// 独有收藏为 nil，排序时回落到 `favoritedAt`。SwiftData 对新增可选列做
    /// 轻量迁移，旧数据为 nil。
    var onlineFavoriteOrder: Int?
    var playCount: Int
    var lastPlayedAt: Date?
    /// 上一次播放这首歌时所在的队列名（「喜爱」「在线搜索」「每日推荐」…）。
    /// 「继续收听」卡片用它还原真实来源，而不是把自己盖上去。SwiftData 对
    /// 新增的可选列做轻量迁移，旧数据为 nil。
    var lastSourceTitle: String?
    var lastPosition: Double
    @Attribute(.externalStorage) var artworkData: Data?
    var embeddedLyrics: String?
    var isUnavailable: Bool

    init(
        id: UUID = UUID(),
        title: String,
        artist: String,
        album: String,
        duration: Double,
        source: SongSource,
        localPath: String? = nil,
        mediaLibraryID: String? = nil,
        externalID: String? = nil,
        onlineProviderID: String? = nil,
        onlineArtworkURL: String? = nil,
        artworkData: Data? = nil,
        embeddedLyrics: String? = nil,
        isUnavailable: Bool = false,
        dateAdded: Date = Date(),
        modifiedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.sourceRaw = source.rawValue
        self.localPath = localPath
        self.mediaLibraryID = mediaLibraryID
        self.externalID = externalID
        self.onlineProviderID = onlineProviderID
        self.onlineArtworkURL = onlineArtworkURL
        self.dateAdded = dateAdded
        self.modifiedAt = modifiedAt
        self.metadataCheckedAt = nil
        self.isFavorite = false
        self.favoritedAt = nil
        self.onlineFavoriteOrder = nil
        self.playCount = 0
        self.lastPlayedAt = nil
        self.lastPosition = 0
        self.artworkData = artworkData
        self.embeddedLyrics = embeddedLyrics
        self.isUnavailable = isUnavailable
    }

    var source: SongSource {
        get { SongSource(rawValue: sourceRaw) ?? .imported }
        set { sourceRaw = newValue.rawValue }
    }

    var localURL: URL? {
        guard let localPath else { return nil }
        return AppDirectories.musicDirectory.appendingPathComponent(localPath)
    }

    /// Whether removing this song also deletes audio from disk.
    ///
    /// Only imported songs own a file: the file in the sandbox *is* the song.
    /// A media-library song is a reference to something the system owns, and its
    /// audio stays where it is.
    var ownsAudioFile: Bool {
        source == .imported && localPath?.isEmpty == false
    }

    /// Whether removing this song only removes Sylara's reference to it.
    ///
    /// iOS gives third-party apps no way to delete from the user's music library —
    /// `MediaPlayer` can only read — so the wording has to say "remove" rather
    /// than promise a deletion the platform does not permit.
    var isReferenceOnly: Bool {
        !ownsAudioFile
    }

    /// Menu label for removing this song, worded for what actually happens.
    var removalActionTitle: String {
        isReferenceOnly ? "从 Sylara 移除" : "从 Sylara 删除"
    }

    /// Confirmation text shown next to the removal action.
    var removalExplanation: String {
        switch source {
        case .imported:
            return "同时从 Sylara 的沙盒中删除这个音频文件。"
        case .mediaLibrary:
            return "只移除 Sylara 中的记录，不会删除系统音乐库里的原文件。"
        case .online:
            return "只从资料库移除这条在线歌曲，不会影响音源平台上的内容。"
        }
    }

    var displayArtist: String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知歌手" : artist
    }

    /// 多人合作时拆出的歌手列表（保留顺序）。
    ///
    /// 常见分隔符（/ ／ 、 ; ， , & |）以及 feat./featuring 后面的人都拆掉；
    /// 拆不出来（单个歌手）就返回原样的单元素列表。
    var artistList: [String] {
        var text = artist
        // "feat. xxx" 之类：截到关键字之前。
        if let range = text.range(
            of: "feat",
            options: [.caseInsensitive, .diacriticInsensitive]
        ) {
            text = String(text[..<range.lowerBound])
        }
        let separators = CharacterSet(charactersIn: "/／、;；,，&|")
        let parts = text
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [displayArtist] : parts
    }

    /// 多人合作时拆出的第一位主唱。
    ///
    /// 歌手页按整串搜索不吃分隔符——"邓紫棋/林俊杰"作为一个词去搜是空的。
    var primaryArtist: String {
        artistList.first ?? displayArtist
    }

    var displayAlbum: String {
        album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知专辑" : album
    }

    var durationText: String {
        guard duration.isFinite, duration > 0 else { return "--:--" }
        let total = Int(duration.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var matchKey: String {
        let normalizedTitle = title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedArtist = artist.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAlbum = album.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let roundedDuration = Int((duration * 2).rounded())
        return "\(normalizedTitle)|\(normalizedArtist)|\(normalizedAlbum)|\(roundedDuration)"
    }

    /// Identity of the current cover art, used as a cache key by the artwork
    /// cache, the view layer and the animated artwork renderer.
    ///
    /// This is read on every redraw of every visible cell. Hashing the payload on
    /// each access became a measurable cost once the player started publishing a
    /// time update five times a second, so results are memoised per song. The
    /// cache is keyed by payload size, which is enough because every write path
    /// replaces the whole payload and also clears the artwork cache.
    var artworkCacheKey: String {
        if let artworkData, !artworkData.isEmpty {
            if let cached = Self.memoizedArtworkKey(
                for: songKey,
                byteCount: artworkData.count
            ) {
                return cached
            }
            let key = artworkData.stableHash
            Self.storeArtworkKey(key, for: songKey, byteCount: artworkData.count)
            return key
        }
        Self.invalidateArtworkKey(for: songKey)
        // 在线封面地址参与身份：同一首歌换封面源（例如搜索结果的歌曲封面替换
        // 资料库/歌单时代写入的专辑图）时，key 随之变化——ArtworkImageCache 的
        // 版本比对、ArtworkView 的 task id、锁屏 static/animated artwork 缓存、
        // 页面取色/背景全部以这个 key 为身份，自动失效重取，不需要逐个清理。
        // 地址进哈希而不是原文：key 还会被拼进锁屏视频文件名，URL 里的
        // /:?& 字符不能直接当文件名。FNV-1a 纯算术，跨启动稳定。
        let urlSuffix: String
        if let onlineArtworkURL, !onlineArtworkURL.isEmpty {
            urlSuffix = "-\(Self.artworkURLHash(onlineArtworkURL))"
        } else {
            urlSuffix = ""
        }
        if let mediaLibraryID {
            return "media-\(mediaLibraryID)\(urlSuffix)"
        }
        // 在线歌没有 artworkData 也没有 mediaLibraryID，旧版统一返回 "empty"，
        // 于是所有在线歌共用一个缓存身份：锁屏 static artwork、widget 封面导出
        // 谁最后写入谁覆盖，表现为“compact/控制中心显示上一首，全屏显示当前首”
        // （全屏走 songID 所以正确）。改用 externalID 派生唯一 key；覆盖不到的
        // 情况再退回封面 URL，最后才用 song.id 兜底，保证每首歌互不串台。
        if let externalID, !externalID.isEmpty {
            return "online-\(onlineProviderID ?? "netease")-\(externalID)\(urlSuffix)"
        }
        if let onlineArtworkURL, !onlineArtworkURL.isEmpty {
            // 同样只进哈希：这个 key 也会被拼进锁屏视频文件名，URL 原文里的
            // /:?& 不能出现在文件名里。
            return "onlineurl-\(Self.artworkURLHash(onlineArtworkURL))"
        }
        return "song-\(id.uuidString)"
    }

    /// 在线封面地址的跨启动稳定哈希（FNV-1a，64 位，36 进制）。
    private static func artworkURLHash(_ urlString: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in urlString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 36)
    }

    private var songKey: UUID { id }

    /// Process-wide memo of cover-art keys, guarded by a lock because `Song` is
    /// not actor-isolated: the key is read from view bodies on the main actor
    /// and from background artwork work.
    private static let artworkKeyLock = NSLock()
    private static var artworkKeyStorage: [UUID: (byteCount: Int, key: String)] = [:]

    private static func memoizedArtworkKey(for songID: UUID, byteCount: Int) -> String? {
        artworkKeyLock.lock()
        defer { artworkKeyLock.unlock() }
        guard let cached = artworkKeyStorage[songID], cached.byteCount == byteCount else {
            return nil
        }
        return cached.key
    }

    private static func storeArtworkKey(_ key: String, for songID: UUID, byteCount: Int) {
        artworkKeyLock.lock()
        defer { artworkKeyLock.unlock() }
        artworkKeyStorage[songID] = (byteCount: byteCount, key: key)
        // Bound the memo so it cannot outlive the library it describes.
        if artworkKeyStorage.count > 4_096 {
            artworkKeyStorage.removeAll()
        }
    }

    static func invalidateArtworkKey(for songID: UUID) {
        artworkKeyLock.lock()
        defer { artworkKeyLock.unlock() }
        artworkKeyStorage.removeValue(forKey: songID)
    }
}

extension Song {
    static func uniqueList(_ songs: [Song]) -> [Song] {
        var seen = Set<UUID>()
        return songs.filter { seen.insert($0.id).inserted }
    }
}

private extension Data {
    var stableHash: String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for value in UInt64(count).words {
            hash ^= UInt64(value)
            hash &*= 1_099_511_628_211
        }
        let lastSampleStart = Swift.max(0, count - 64)
        let sampleStarts = Set([
            0,
            Swift.max(0, (count - 64) / 3),
            Swift.max(0, (count - 64) * 2 / 3),
            lastSampleStart
        ])
        for start in sampleStarts.sorted() {
            let end = Swift.min(count, start + 64)
            for byte in self[start..<end] {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
        }
        return String(hash, radix: 16)
    }
}
