import Foundation
import SwiftData

@Model
final class Playlist {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist) var items: [PlaylistItem]

    init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.items = []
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

    var coverSong: Song? {
        orderedSongs.first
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
