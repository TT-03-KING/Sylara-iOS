import Foundation
import MediaPlayer
import UIKit

enum MediaLibraryError: LocalizedError {
    case denied
    case restricted

    var errorDescription: String? {
        switch self {
        case .denied:
            return "没有媒体库访问权限，请在系统设置中允许 Sylara 访问媒体与 Apple Music。"
        case .restricted:
            return "当前设备限制了媒体库访问。"
        }
    }
}

enum MediaLibraryService {
    /// Cached lookup of the whole library keyed by persistent ID.
    ///
    /// `mediaItem(withPersistentID:)` used to build a fresh `MPMediaQuery.songs()`
    /// and filter it — a full library query to find one song — and it is called
    /// several times per song change. The cache is filled once and dropped
    /// whenever the system reports a library change.
    @MainActor
    private final class ItemCache {
        private var items: [UInt64: MPMediaItem]?

        func value() -> [UInt64: MPMediaItem]? { items }

        func store(_ items: [UInt64: MPMediaItem]) { self.items = items }

        func item(for id: UInt64) -> MPMediaItem? { items?[id] }

        func invalidate() { items = nil }
    }

    @MainActor private static let itemCache = ItemCache()

    /// Keeps the system media library query cache fresh while the app runs, so
    /// songs added or removed outside the app are picked up by the next sync.
    static func startObservingLibraryChanges() {
        MPMediaLibrary.default().beginGeneratingLibraryChangeNotifications()
        NotificationCenter.default.addObserver(
            forName: .MPMediaLibraryDidChange,
            object: nil,
            queue: .main
        ) { _ in
            // The handler runs off the main actor, so hop across before touching
            // the cache.
            Task { @MainActor in
                invalidateItemCache()
            }
        }
    }

    @MainActor
    static func invalidateItemCache() {
        itemCache.invalidate()
    }

    /// Requests media-library access.
    ///
    /// The system callback is raced against a timeout: if it never arrives the
    /// import overlay would otherwise stay on screen forever with no way for the
    /// user to tell that nothing is happening.
    static func requestAuthorization() async throws {
        if MPMediaLibrary.authorizationStatus() == .authorized {
            return
        }

        let status = await withTaskGroup(
            of: MPMediaLibraryAuthorizationStatus?.self,
            returning: MPMediaLibraryAuthorizationStatus?.self
        ) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    MPMediaLibrary.requestAuthorization { status in
                        continuation.resume(returning: status)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        switch status {
        case .authorized:
            return
        case .restricted:
            throw MediaLibraryError.restricted
        case .denied, .notDetermined, .none:
            throw MediaLibraryError.denied
        @unknown default:
            throw MediaLibraryError.denied
        }
    }

    /// Fetches lightweight candidates. Artwork is intentionally not read here:
    /// decoding cover art for a whole library up front is very expensive and
    /// can exhaust memory on large libraries.
    ///
    /// The scan also fills the persistent-ID cache, so the per-song lookups that
    /// playback and artwork do afterwards are dictionary hits instead of fresh
    /// library queries.
    @MainActor
    static func fetchSongs() async -> [ImportedSongCandidate] {
        let items = MPMediaQuery.songs().items ?? []
        var byID: [UInt64: MPMediaItem] = [:]
        byID.reserveCapacity(items.count)
        var candidates: [ImportedSongCandidate] = []
        candidates.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            byID[item.persistentID] = item
            guard item.mediaType.contains(.music) else { continue }
            let title = (item.title?.nonEmpty).map(TextDecoding.repaired) ?? "未知歌曲"
            let artist = (item.artist?.nonEmpty ?? item.albumArtist?.nonEmpty)
                .map(TextDecoding.repaired) ?? "未知歌手"
            let album = (item.albumTitle?.nonEmpty).map(TextDecoding.repaired) ?? "未知专辑"
            let duration = max(0, item.playbackDuration)
            let assetURL = item.assetURL

            candidates.append(
                ImportedSongCandidate(
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    localPath: "",
                    artworkData: nil,
                    embeddedLyrics: (item.lyrics?.nonEmpty).map(TextDecoding.repaired),
                    source: .mediaLibrary,
                    mediaLibraryID: String(item.persistentID),
                    isUnavailable: assetURL == nil,
                    // `assetURL` is an `ipod-library://` pseudo URL, so the file
                    // system cannot report its timestamp. The media library's own
                    // "date added" is the closest reliable equivalent and gives
                    // every row a distinct value, which is what the sort needs.
                    modifiedAt: item.dateAdded
                )
            )

            if index.isMultiple(of: 32) {
                await Task.yield()
            }
        }
        itemCache.store(byID)
        return candidates
    }

    @MainActor
    static func artworkData(forPersistentID id: String) -> Data? {
        guard let item = mediaItem(withPersistentID: id) else { return nil }
        return artworkData(from: item, targetSize: CGSize(width: 900, height: 900))
    }

    @MainActor
    static func mediaItem(withPersistentID id: String) -> MPMediaItem? {
        guard let numericID = UInt64(id) else { return nil }
        if let cached = itemCache.item(for: numericID) {
            return cached
        }
        // A cold cache is the normal state right after launch: the library is only
        // queried during an import or a sync, so on a fresh start every lookup
        // used to miss. That made every media-library song look like a file that
        // had been moved — the launch restore, and the first tap on any song,
        // failed with "歌曲文件不可用" until the user ran a full sync. Build the
        // index on the first miss instead; `allItems` keeps it until the system
        // reports that the library changed.
        return allItems()[numericID]
    }

    @MainActor
    static func mediaItems(withPersistentIDs ids: [String]) -> [String: MPMediaItem] {
        let numericIDs = Set(ids.compactMap { UInt64($0) })
        guard !numericIDs.isEmpty else { return [:] }

        let all = allItems()
        var result: [String: MPMediaItem] = [:]
        for numericID in numericIDs {
            if let item = all[numericID] {
                result[String(numericID)] = item
            }
        }
        return result
    }

    /// Lazily materialises the library once and reuses it until the system
    /// reports a change.
    @MainActor
    private static func allItems() -> [UInt64: MPMediaItem] {
        if let cached = itemCache.value() { return cached }
        var built: [UInt64: MPMediaItem] = [:]
        for item in MPMediaQuery.songs().items ?? [] {
            built[item.persistentID] = item
        }
        itemCache.store(built)
        return built
    }

    private static func artworkData(from item: MPMediaItem, targetSize: CGSize) -> Data? {
        guard let image = item.artwork?.image(at: targetSize) else { return nil }
        return image.jpegData(compressionQuality: 0.82)
    }
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
