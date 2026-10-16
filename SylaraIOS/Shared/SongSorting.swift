import Foundation

/// The single source of truth for ordering songs in every list and grid.
///
/// Before this existed, `LibraryView`, `FavoritesView` and `PlaylistDetailView`
/// each carried their own copy of the sort, and two of them hardcoded a title
/// sort that ignored the user's choice in Settings entirely.
///
/// Every comparison ends with the song's `id` as a final tie-breaker. Swift's
/// `sorted(by:)` is not a stable sort, so without a total order two songs that
/// compare equal could swap places on every single redraw. That was exactly why
/// a freshly imported library appeared to shuffle itself: the whole batch shared
/// one `dateAdded` timestamp, so every one of them compared equal.
enum SongSorting {
    static func sort(_ songs: [Song], by sort: LibrarySort) -> [Song] {
        switch sort {
        case .recent:
            return songs.sorted(by: recentlyAdded)
        case .title:
            return songs.sorted(by: byTitle)
        case .artist:
            return songs.sorted(by: byArtist)
        case .album:
            return songs.sorted(by: byAlbum)
        case .playCount:
            return songs.sorted(by: byPlayCount)
        }
    }

    /// Sorts a playlist's songs.
    ///
    /// Deliberately *not* an overload of `sort(_:by:)`: with two overloads taking
    /// different enums, a bare `.title` at a call site matches both `LibrarySort`
    /// and `PlaylistSort` and fails to compile as ambiguous. A distinct name
    /// keeps every call site unambiguous.
    ///
    /// `.manual` keeps the playlist's own order — the sequence the user assembled
    /// by hand in `PlaylistItem.position` — which is already total, so it is
    /// returned untouched rather than re-sorted.
    static func sortPlaylist(_ songs: [Song], by sort: PlaylistSort) -> [Song] {
        guard let resolved = sort.resolved else { return songs }
        return self.sort(songs, by: resolved)
    }

    /// The time a song entered the collection, used by the "recently added"
    /// sort. It prefers the file's own timestamp and falls back to the moment
    /// the row was created, which is all that protected media-library items
    /// have.
    static func addedDate(of song: Song) -> Date {
        song.modifiedAt ?? song.dateAdded
    }

    static func recentlyAdded(_ lhs: Song, _ rhs: Song) -> Bool {
        let lhsDate = addedDate(of: lhs)
        let rhsDate = addedDate(of: rhs)
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        return tieBreak(lhs, rhs)
    }

    static func byTitle(_ lhs: Song, _ rhs: Song) -> Bool {
        let order = compare(lhs.title, rhs.title)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return tieBreak(lhs, rhs)
    }

    static func byArtist(_ lhs: Song, _ rhs: Song) -> Bool {
        let order = compare(lhs.artist, rhs.artist)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return byTitle(lhs, rhs)
    }

    static func byAlbum(_ lhs: Song, _ rhs: Song) -> Bool {
        let order = compare(lhs.album, rhs.album)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return byTitle(lhs, rhs)
    }

    static func byPlayCount(_ lhs: Song, _ rhs: Song) -> Bool {
        if lhs.playCount != rhs.playCount {
            return lhs.playCount > rhs.playCount
        }
        return recentlyAdded(lhs, rhs)
    }

    /// Empty text sorts after real text instead of clumping at the top, so a
    /// library full of missing artist tags does not open on a wall of
    /// "unknown artist".
    private static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsText = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let lhsEmpty = lhsText.isEmpty
        let rhsEmpty = rhsText.isEmpty
        if lhsEmpty != rhsEmpty {
            return lhsEmpty ? .orderedDescending : .orderedAscending
        }
        if lhsEmpty, rhsEmpty {
            return .orderedSame
        }
        return lhsText.localizedStandardCompare(rhsText)
    }

    /// Guarantees a total order so the result never depends on the sort
    /// algorithm's internals.
    private static func tieBreak(_ lhs: Song, _ rhs: Song) -> Bool {
        lhs.id.uuidString < rhs.id.uuidString
    }
}
