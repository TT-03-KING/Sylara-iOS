import Foundation
import SwiftData

enum SongSource: String, Codable, CaseIterable {
    case imported
    case mediaLibrary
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
    var dateAdded: Date
    /// Last time the song entry changed, used by the "recently modified" sort.
    var modifiedAt: Date?
    /// When the stored tags were verified against the file, so the background
    /// tag check runs once per song.
    var metadataCheckedAt: Date?
    var isFavorite: Bool
    var playCount: Int
    var lastPlayedAt: Date?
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
        artworkData: Data? = nil,
        embeddedLyrics: String? = nil,
        isUnavailable: Bool = false
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.sourceRaw = source.rawValue
        self.localPath = localPath
        self.mediaLibraryID = mediaLibraryID
        self.dateAdded = Date()
        self.modifiedAt = nil
        self.metadataCheckedAt = nil
        self.isFavorite = false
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

    var displayArtist: String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未知歌手" : artist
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

    var artworkCacheKey: String {
        if let artworkData, !artworkData.isEmpty {
            return artworkData.stableHash
        }
        if let mediaLibraryID {
            return "media-\(mediaLibraryID)"
        }
        return "empty"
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
