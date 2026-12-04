import Foundation
import SwiftData

@Model
final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist) var items: [PlaylistItem]
    /// A cover the user picked by hand.
    ///
    /// Stored as a plain id rather than a relationship: the chosen song is
    /// ordinary library content, and a relationship would make the playlist hold
    /// a strong reference to a row that the user is free to delete. A missing id
    /// simply falls back to the automatic cover.
    var coverSongID: UUID?
    /// 用户从相册挑的照片封面（压缩后的 JPEG）。优先级高于 `coverSongID`；
    /// nil = 用歌曲封面。SwiftData 对新增可选列做轻量迁移。
    @Attribute(.externalStorage) var customCoverData: Data?

    init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.items = []
        self.coverSongID = nil
        self.customCoverData = nil
    }

    var orderedItems: [PlaylistItem] {
        items.sorted { lhs, rhs in
            if lhs.position == rhs.position {
                return lhs.addedAt < rhs.addedAt
            }
            return lhs.position < rhs.position
        }
    }

    var orderedSongs: [Song] {
        orderedItems.compactMap(\.song)
    }

    /// The song shown as this playlist's cover.
    ///
    /// A hand-picked cover wins. Otherwise it is the *most recently added* song,
    /// not the first: taking the oldest one meant the cover was frozen at
    /// whatever was imported first and never changed as the playlist grew, so the
    /// list of playlists looked stale no matter what the user added.
    var coverSong: Song? {
        if let coverSongID,
           let picked = items.first(where: { $0.song?.id == coverSongID })?.song {
            return picked
        }
        // `orderedItems` is a manual-position order, so the newest addition is the
        // one with the highest position rather than the last array element.
        return orderedItems.last?.song
    }

    /// True when the cover came from an explicit user choice.
    var hasCustomCover: Bool {
        if customCoverData != nil { return true }
        guard let coverSongID else { return false }
        return items.contains { $0.song?.id == coverSongID }
    }

    func setCoverSong(_ song: Song?) {
        coverSongID = song?.id
        updatedAt = Date()
    }

    /// 设置或清除相册照片封面。传 nil 恢复自动封面。
    func setCustomCoverData(_ data: Data?) {
        customCoverData = data
        updatedAt = Date()
    }
}

@Model
final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var position: Int
    var addedAt: Date
    var playlist: Playlist?
    @Relationship(deleteRule: .nullify) var song: Song?

    init(
        id: UUID = UUID(),
        position: Int,
        addedAt: Date = Date(),
        playlist: Playlist? = nil,
        song: Song? = nil
    ) {
        self.id = id
        self.position = position
        self.addedAt = addedAt
        self.playlist = playlist
        self.song = song
    }
}
