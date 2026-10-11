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
    /// Keeps the system media library query cache fresh while the app runs, so
    /// songs added or removed outside the app are picked up by the next sync.
    static func startObservingLibraryChanges() {
        MPMediaLibrary.default().beginGeneratingLibraryChangeNotifications()
    }

    static func requestAuthorization() async throws {
        let status = await withCheckedContinuation { continuation in
            MPMediaLibrary.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }

        switch status {
        case .authorized:
            return
        case .denied:
            throw MediaLibraryError.denied
        case .restricted:
            throw MediaLibraryError.restricted
        case .notDetermined:
            throw MediaLibraryError.denied
        @unknown default:
            throw MediaLibraryError.denied
        }
    }

    /// Fetches lightweight candidates. Artwork is intentionally not read here:
    /// decoding cover art for a whole library up front is very expensive and
    /// can exhaust memory on large libraries.
    static func fetchSongs() async -> [ImportedSongCandidate] {
        let query = MPMediaQuery.songs()
        let items = query.items ?? []
        var candidates: [ImportedSongCandidate] = []
        candidates.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            guard item.mediaType.contains(.music) else { continue }
            let title = (item.title?.nonEmpty).map(TextDecoding.repaired) ?? "未知歌曲"
            let artist = (item.artist?.nonEmpty ?? item.albumArtist?.nonEmpty)
                .map(TextDecoding.repaired) ?? "未知歌手"
            let album = (item.albumTitle?.nonEmpty).map(TextDecoding.repaired) ?? "未知专辑"
            let duration = max(0, item.playbackDuration)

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
                    isUnavailable: item.assetURL == nil,
                    modifiedAt: nil
                )
            )

            if index.isMultiple(of: 32) {
                await Task.yield()
            }
        }
        return candidates
    }

    static func artworkData(forPersistentID id: String) -> Data? {
        guard let item = mediaItem(withPersistentID: id) else { return nil }
        return artworkData(from: item, targetSize: CGSize(width: 900, height: 900))
    }

    static func mediaItem(withPersistentID id: String) -> MPMediaItem? {
        guard let numericID = UInt64(id) else { return nil }
        let predicate = MPMediaPropertyPredicate(
            value: NSNumber(value: numericID),
            forProperty: MPMediaItemPropertyPersistentID,
            comparisonType: .equalTo
        )
        let query = MPMediaQuery.songs()
        query.addFilterPredicate(predicate)
        return query.items?.first
    }

    static func mediaItems(withPersistentIDs ids: [String]) -> [String: MPMediaItem] {
        let numericIDs = Set(ids.compactMap { UInt64($0) })
        guard !numericIDs.isEmpty else { return [:] }

        let query = MPMediaQuery.songs()
        let items = query.items ?? []
        var result: [String: MPMediaItem] = [:]
        for item in items where numericIDs.contains(item.persistentID) {
            result[String(item.persistentID)] = item
        }
        return result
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
