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

    /// Sorts the favourites list. Identical to `sort(_:by:)` except for
    /// `.recent`, which means "recently **favourited**" here: a song favourited
    /// a year after it entered the library should lead this list, not stay
    /// buried at its library position. Every other criterion is about the song
    /// itself, so they are unchanged.
    static func sortFavorites(_ songs: [Song], by sort: LibrarySort) -> [Song] {
        switch sort {
        case .recent:
            return songs.sorted(by: recentlyFavorited)
        default:
            // `sort` 在这里被参数名遮住了，必须显式写 `Self.sort`。
            return Self.sort(songs, by: sort)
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

    /// The moment the song was last favourited. Legacy rows carry no stamp and
    /// fall back to the library-add time, so the initial order equals the old
    /// behaviour until the user favourites something again.
    static func favoritedDate(of song: Song) -> Date {
        song.favoritedAt ?? song.dateAdded
    }

    /// 云端「我喜欢的音乐」的顺序是独立的列表位置，与收藏时间是两回事。
    /// 有云端位置的行一律按它升序（0 最前）排在最前面，严格复现网易云的顺序；
    /// 本地独有收藏（没有云端位置）排在后面，按最近收藏时间倒序。
    ///
    /// 之前把位置编码进 `favoritedAt`，本地一点红心就用真实时间把它冲掉，
    /// 顺序随之乱掉。分开存之后两条时间线互不干扰。
    static func recentlyFavorited(_ lhs: Song, _ rhs: Song) -> Bool {
        switch (lhs.onlineFavoriteOrder, rhs.onlineFavoriteOrder) {
        case let (l?, r?):
            if l != r { return l < r }
            return tieBreak(lhs, rhs)
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            let lhsDate = favoritedDate(of: lhs)
            let rhsDate = favoritedDate(of: rhs)
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return tieBreak(lhs, rhs)
        }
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
    ///
    /// The locale is pinned to `zh_CN` rather than following the device: the
    /// same list asked to sort the same way must produce the same order on two
    /// devices, and `localizedStandardCompare` answers to whatever region and
    /// language settings each device happens to carry. `forcedOrdering` makes
    /// compare-equal strings deterministic as well. `.numeric` keeps the
    /// "第2首 < 第10首" behaviour `localizedStandardCompare` provided.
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
        return lhsText.compare(
            rhsText,
            options: [.caseInsensitive, .numeric, .forcedOrdering],
            locale: pinnedSortLocale
        )
    }

    /// One locale for every device, so text ordering cannot differ between them.
    private static let pinnedSortLocale = Locale(identifier: "zh_CN")

    /// Guarantees a total order so the result never depends on the sort
    /// algorithm's internals.
    ///
    /// The tie-break chain uses only fields that describe the *song*, never
    /// device-local data: a per-device random `id` used to be the final
    /// tie-breaker, which made two devices with identical libraries order
    /// same-titled songs differently. Song fields alone decide here, and the
    /// random id survives only as an unreachable last resort for two rows that
    /// are literally the same song object.
    private static func tieBreak(_ lhs: Song, _ rhs: Song) -> Bool {
        if lhs.duration != rhs.duration {
            return lhs.duration < rhs.duration
        }
        if lhs.externalID != rhs.externalID {
            return lhs.externalID ?? "" < rhs.externalID ?? ""
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
