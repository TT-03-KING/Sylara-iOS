import AVFoundation
import Foundation
import MediaPlayer
import Observation
import SwiftData

@MainActor
@Observable
final class LibraryStore {
    let container: ModelContainer
    var importProgress: ImportProgress?
    var errorPresentation: AppErrorPresentation?
    var noticeMessage: String?
    @ObservationIgnored var onMediaLibrarySongsDeleted: (([Song]) -> Void)?

    @ObservationIgnored private let context: ModelContext

    init(container: ModelContainer) {
        self.container = container
        // Share the SwiftUI container context so the library UI and the store
        // never disagree about inserted, updated or deleted songs.
        context = container.mainContext
        context.autosaveEnabled = true
    }

    static func makeContainer() -> ModelContainer {
        let schema = Schema([
            Song.self,
            Playlist.self,
            PlaylistItem.self
        ])
        let configuration = ModelConfiguration(
            "Sylara",
            schema: schema,
            isStoredInMemoryOnly: false,
            allowsSave: true
        )

        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("无法创建 Sylara 数据库：\(error.localizedDescription)")
        }
    }

    func prepare() {
        AppLog.log("Library prepare started")
        do {
            try AppDirectories.prepare()
            let songs = try fetchSongs()
            for song in songs where song.source == .imported {
                guard let url = song.localURL else {
                    song.isUnavailable = true
                    continue
                }
                song.isUnavailable = !FileManager.default.fileExists(atPath: url.path)
            }
            let needsMigration = UserDefaults.standard.integer(forKey: Self.textMigrationKey)
                < Self.textMigrationVersion
            if needsMigration {
                migrateStoredText(in: songs)
                UserDefaults.standard.set(
                    Self.textMigrationVersion,
                    forKey: Self.textMigrationKey
                )
            }
            try save()
            AppLog.log("Library prepare finished, songs=\(songs.count)")
        } catch {
            AppLog.log("Library prepare failed: \(error.localizedDescription)")
            present(error, title: "资料库初始化失败")
        }
    }

    private static let textMigrationKey = "sylara.ios.textMigrationVersion"
    private static let textMigrationVersion = 1

    // MARK: - Tag verification

    /// Verifies one song's tags. Used when playback starts so a wrong name is
    /// corrected the moment the user looks at it.
    func verifyTagsForPlayingSong(_ song: Song) {
        guard song.metadataCheckedAt == nil, Self.needsTagCheck(song) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.verifyTags(of: song)
            try? self.save()
        }
    }

    /// Reads the tags of every song that has not been checked yet. It is awaited
    /// from the import and sync, while their progress overlay is still on
    /// screen, so browsing afterwards and every later launch have nothing left
    /// to read. Tag reads are I/O bound, so several run at once.
    private func verifyAllTags() async {
        guard let songs = try? fetchSongs() else { return }
        let pending = songs
            .filter { $0.metadataCheckedAt == nil && Self.needsTagCheck($0) }
            .sorted { lhs, rhs in
                let lhsDate = lhs.lastPlayedAt ?? lhs.dateAdded
                let rhsDate = rhs.lastPlayedAt ?? rhs.dateAdded
                return lhsDate > rhsDate
            }
        guard !pending.isEmpty else { return }

        let total = pending.count
        AppLog.log("Tag sweep started, songs=\(total)")
        var checked = 0
        var repaired = 0

        for chunk in pending.chunked(into: 4) {
            var requests: [(song: Song, url: URL, current: (title: String, artist: String, album: String))] = []
            for song in chunk {
                guard let url = fileURL(for: song) else {
                    // Nothing readable: mark it so it is not retried forever.
                    song.metadataCheckedAt = Date()
                    checked += 1
                    continue
                }
                requests.append((song, url, (song.title, song.artist, song.album)))
            }

            let refinements = await withTaskGroup(
                of: (Int, (title: String?, artist: String?, album: String?)?).self,
                returning: [(Int, (title: String?, artist: String?, album: String?)?)].self
            ) { group in
                for (index, request) in requests.enumerated() {
                    let url = request.url
                    let current = request.current
                    group.addTask {
                        let refined = await FileImportService.refinedMetadata(
                            for: AVURLAsset(url: url),
                            current: current
                        )
                        return (index, refined)
                    }
                }
                var results: [(Int, (title: String?, artist: String?, album: String?)?)] = []
                for await result in group {
                    results.append(result)
                }
                return results
            }

            for (index, refined) in refinements where requests.indices.contains(index) {
                let song = requests[index].song
                song.metadataCheckedAt = Date()
                checked += 1
                guard let refined = refined else { continue }
                var changed = false
                if let title = refined.title, title != song.title {
                    song.title = title
                    changed = true
                }
                if let artist = refined.artist, artist != song.artist {
                    song.artist = artist
                    changed = true
                }
                if let album = refined.album, album != song.album {
                    song.album = album
                    changed = true
                }
                if changed {
                    song.modifiedAt = Date()
                    repaired += 1
                    AppLog.log("Repaired tags for \(song.title)")
                }
            }

            try? save()
            importProgress = ImportProgress(
                title: "正在整理歌曲信息",
                completed: checked,
                total: total,
                artworkData: importProgress?.artworkData
            )
        }
        AppLog.log("Tag verification finished, checked=\(checked), repaired=\(repaired)")
    }

    @discardableResult
    private func verifyTags(of song: Song) async -> Bool {
        // Mark first: a song that cannot be read is not retried on every launch.
        song.metadataCheckedAt = Date()
        guard let url = fileURL(for: song) else { return false }
        let asset = AVURLAsset(url: url)
        guard let refined = await FileImportService.refinedMetadata(
            for: asset,
            current: (title: song.title, artist: song.artist, album: song.album)
        ) else {
            return false
        }

        var changed = false
        if let title = refined.title, title != song.title {
            song.title = title
            changed = true
        }
        if let artist = refined.artist, artist != song.artist {
            song.artist = artist
            changed = true
        }
        if let album = refined.album, album != song.album {
            song.album = album
            changed = true
        }
        if changed {
            song.modifiedAt = Date()
            AppLog.log("Repaired tags for \(song.title)")
        }
        song.metadataCheckedAt = Date()
        return changed
    }

    /// Only songs with non ASCII text can have been decoded with the wrong
    /// charset, so pure ASCII titles are skipped entirely.
    private static func needsTagCheck(_ song: Song) -> Bool {
        let text = song.title + song.artist + song.album
        return !text.unicodeScalars.allSatisfy(\.isASCII)
    }

    private func fileURL(for song: Song) -> URL? {
        if let url = song.localURL {
            return url
        }
        guard let id = song.mediaLibraryID else { return nil }
        return MediaLibraryService.mediaItem(withPersistentID: id)?.assetURL
    }

    // MARK: - Artwork preload

    /// Fills in missing cover art and verifies tags while the import or sync
    /// overlay is still visible, so nothing is left to load afterwards.
    func runPostImportMaintenance() async {
        await backfillMissingArtwork()
        await fillMissingArtwork()
        await verifyAllTags()
    }

    /// Re-reads the artwork of local songs that have none, for example because
    /// an earlier version only looked for two artwork identifiers and so missed
    /// the ID3 APIC frame of MP3 files. Runs once per song.
    private func backfillMissingArtwork() async {
        guard let songs = try? fetchSongs() else { return }
        let pending = songs.filter { $0.artworkData == nil && $0.source == .imported }
        guard !pending.isEmpty else { return }

        var filled = 0
        for song in pending {
            guard let url = song.localURL,
                  FileManager.default.fileExists(atPath: url.path) else {
                continue
            }
            let asset = AVURLAsset(url: url)
            guard let items = try? await asset.load(.commonMetadata) else { continue }
            let formats = (try? await asset.load(.availableMetadataFormats)) ?? []
            var allItems = items
            for format in formats {
                if let extra = try? await asset.loadMetadata(for: format) {
                    allItems.append(contentsOf: extra)
                }
            }
            guard let raw = await FileImportService.artworkPayload(in: allItems),
                  let compressed = FileImportService.compressArtworkForBackfill(raw) else {
                continue
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = compressed
            song.modifiedAt = Date()
            filled += 1
            if filled.isMultiple(of: 8) {
                try? save()
            }
        }
        try? save()
        if filled > 0 {
            AppLog.log("Artwork backfill finished, filled=\(filled), pending=\(pending.count)")
        }
    }

    /// Loads the cover of one song right away, used when it starts playing.
    func preloadArtwork(for song: Song) {
        guard song.artworkData == nil, let mediaID = song.mediaLibraryID else { return }
        Task { @MainActor [weak self] in
            guard let data = MediaLibraryService.artworkData(forPersistentID: mediaID) else {
                return
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = data
            try? self?.save()
        }
    }

    private func fillMissingArtwork() async {
        guard let songs = try? fetchSongs() else { return }
        let pending = songs.filter { $0.artworkData == nil && $0.mediaLibraryID != nil }
        guard !pending.isEmpty else { return }

        var filled = 0
        for (index, song) in pending.enumerated() {
            guard let mediaID = song.mediaLibraryID,
                  let data = MediaLibraryService.artworkData(forPersistentID: mediaID) else {
                continue
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = data
            filled += 1
            if index.isMultiple(of: 8) {
                try? save()
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        try? save()
        AppLog.log("Artwork fill finished, filled=\(filled), pending=\(pending.count)")
    }

    /// Repairs text that older versions stored with the wrong encoding and
    /// clears playback positions, which are no longer remembered.
    private func migrateStoredText(in songs: [Song]) {
        var repairedCount = 0
        for song in songs {
            let title = TextDecoding.repaired(song.title)
            if title != song.title {
                song.title = title
                repairedCount += 1
            }
            let artist = TextDecoding.repaired(song.artist)
            if artist != song.artist {
                song.artist = artist
                repairedCount += 1
            }
            let album = TextDecoding.repaired(song.album)
            if album != song.album {
                song.album = album
                repairedCount += 1
            }
            if let lyrics = song.embeddedLyrics {
                let repaired = TextDecoding.repaired(lyrics)
                if repaired != lyrics {
                    song.embeddedLyrics = repaired
                    repairedCount += 1
                }
            }
            if song.lastPosition != 0 {
                song.lastPosition = 0
            }
        }
        if repairedCount > 0 {
            AppLog.log("Repaired mis-encoded library text, fields=\(repairedCount)")
        }
    }

    func fetchSongs() throws -> [Song] {
        let descriptor = FetchDescriptor<Song>(
            sortBy: [SortDescriptor(\Song.dateAdded, order: .reverse)]
        )
        return try context.fetch(descriptor)
    }

    func fetchPlaylists() throws -> [Playlist] {
        let descriptor = FetchDescriptor<Playlist>(
            sortBy: [SortDescriptor(\Playlist.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor)
    }

    @discardableResult
    func importPickedFiles(
        _ urls: [URL],
        markFavorite: Bool = false
    ) async -> [Song] {
        guard !urls.isEmpty else { return [] }
        AppLog.log("Local import started, files=\(urls.count)")
        importProgress = ImportProgress(
            title: "正在导入歌曲",
            completed: 0,
            total: urls.count,
            artworkData: nil
        )
        defer { importProgress = nil }
        var importedSongs: [Song] = []

        do {
            let existingSongs = try fetchSongs()
            var existingMediaIDs = Set(existingSongs.compactMap(\.mediaLibraryID))
            var existingKeys = Set(existingSongs.map(\.matchKey))
            var importedCount = 0
            var failedCount = 0
            var lastArtwork: Data?

            for (index, url) in urls.enumerated() {
                importProgress = ImportProgress(
                    title: "正在导入 \(url.deletingPathExtension().lastPathComponent)",
                    completed: index,
                    total: urls.count,
                    artworkData: lastArtwork
                )

                let candidates: [ImportedSongCandidate]
                do {
                    candidates = try await FileImportService.importAudioFiles([url])
                } catch {
                    AppLog.log("Local import failed for \(url.lastPathComponent): \(error.localizedDescription)")
                    failedCount += 1
                    continue
                }
                for candidate in candidates {
                    lastArtwork = candidate.artworkData ?? lastArtwork
                    guard let song = makeSong(
                        from: candidate,
                        existingMediaIDs: &existingMediaIDs,
                        existingKeys: &existingKeys
                    ) else {
                        continue
                    }
                    song.isFavorite = markFavorite
                    context.insert(song)
                    importedSongs.append(song)
                    importedCount += 1
                }
                try save()
                await Task.yield()
            }

            if failedCount > 0 {
                noticeMessage = "已导入 \(importedCount) 首，跳过 \(failedCount) 个无法读取的文件"
            } else {
                noticeMessage = importedCount > 0
                    ? "已导入 \(importedCount) 首歌曲"
                    : "所选歌曲都已在资料库中"
            }
            return importedSongs
        } catch {
            AppLog.log("Local import aborted: \(error.localizedDescription)")
            present(error, title: "导入歌曲失败")
            return importedSongs
        }
    }

    func importSystemMediaLibrary() async {
        AppLog.log("System media library import requested")
        importProgress = ImportProgress(title: "正在请求媒体库权限", completed: 0, total: 0)
        do {
            try await MediaLibraryService.requestAuthorization()
        } catch {
            importProgress = nil
            AppLog.log("System media library authorization failed: \(error.localizedDescription)")
            present(error, title: "无法访问媒体库")
            return
        }

        importProgress = ImportProgress(title: "正在扫描系统音乐", completed: 0, total: 0)
        defer { importProgress = nil }

        let candidates = await MediaLibraryService.fetchSongs()
        AppLog.log("System media library scan returned \(candidates.count) songs")
        importProgress = ImportProgress(
            title: "正在整理歌曲",
            completed: 0,
            total: candidates.count,
            artworkData: nil
        )

        do {
            let existingSongs = try fetchSongs()
            var existingMediaIDs = Set(existingSongs.compactMap(\.mediaLibraryID))
            var existingKeys = Set(existingSongs.map(\.matchKey))
            var importedCount = 0
            var artworkFetched = 0

            for (index, candidate) in candidates.enumerated() {
                var candidate = candidate
                if candidate.artworkData == nil,
                   let mediaID = candidate.mediaLibraryID {
                    candidate.artworkData = MediaLibraryService.artworkData(
                        forPersistentID: mediaID
                    )
                }
                importProgress = ImportProgress(
                    title: "正在读取 \(candidate.title)",
                    completed: index,
                    total: candidates.count,
                    artworkData: candidate.artworkData
                )
                if let song = makeSong(
                    from: candidate,
                    existingMediaIDs: &existingMediaIDs,
                    existingKeys: &existingKeys
                ) {
                    context.insert(song)
                    importedCount += 1
                    if song.artworkData != nil {
                        artworkFetched += 1
                    }
                }
                if index.isMultiple(of: 20) {
                    try save()
                    await Task.yield()
                }
            }

            try save()
            noticeMessage = importedCount > 0
                ? "已从系统媒体库导入 \(importedCount) 首歌曲"
                : "媒体库中的歌曲已经全部导入"
            AppLog.log("System media library import completed, imported=\(importedCount)")
            AppLog.log("Media library import artwork: \(artworkFetched)/\(importedCount)")
            await runPostImportMaintenance()
        } catch {
            AppLog.log("System media library import failed: \(error.localizedDescription)")
            present(error, title: "媒体库导入失败")
        }
    }

    func toggleFavorite(_ song: Song) {
        song.isFavorite.toggle()
        try? save()
        notifyFavoriteStateChanged(for: [song])
    }

    func setFavorite(_ songs: [Song], favorite: Bool) {
        let uniqueSongs = Song.uniqueList(songs)
        for song in uniqueSongs {
            song.isFavorite = favorite
        }
        try? save()
        notifyFavoriteStateChanged(for: uniqueSongs)
    }

    @discardableResult
    func createPlaylist(named rawName: String) -> Playlist? {
        let name = normalizePlaylistName(rawName)
        guard !name.isEmpty else { return nil }

        do {
            let playlist = Playlist(name: name)
            context.insert(playlist)
            try save()
            return playlist
        } catch {
            present(error, title: "新建歌单失败")
            return nil
        }
    }

    func renamePlaylist(_ playlist: Playlist, to rawName: String) {
        let name = normalizePlaylistName(rawName)
        guard !name.isEmpty else { return }
        playlist.name = name
        playlist.updatedAt = Date()
        try? save()
    }

    func deletePlaylist(_ playlist: Playlist) {
        context.delete(playlist)
        try? save()
    }

    func addSongs(_ songs: [Song], to playlist: Playlist) {
        var existingIDs = Set(playlist.items.compactMap { $0.song?.id })
        var nextPosition = (playlist.items.map(\.position).max() ?? -1) + 1
        var inserted = 0

        for song in Song.uniqueList(songs) where !existingIDs.contains(song.id) {
            let item = PlaylistItem(
                position: nextPosition,
                playlist: nil,
                song: song
            )
            context.insert(item)
            playlist.items.append(item)
            if item.playlist == nil {
                item.playlist = playlist
            }
            existingIDs.insert(song.id)
            nextPosition += 1
            inserted += 1
        }

        playlist.updatedAt = Date()
        do {
            try save()
            noticeMessage = inserted > 0
                ? "已加入 \(inserted) 首歌曲"
                : "这些歌曲已经在歌单中"
        } catch {
            present(error, title: "加入歌单失败")
        }
    }

    func syncSystemMediaLibrary() async {
        AppLog.log("System media library sync requested")
        importProgress = ImportProgress(title: "正在请求媒体库权限", completed: 0, total: 0)
        do {
            try await MediaLibraryService.requestAuthorization()
        } catch {
            importProgress = nil
            present(error, title: "无法访问媒体库")
            return
        }

        importProgress = ImportProgress(title: "正在扫描系统音乐", completed: 0, total: 0)
        defer { importProgress = nil }
        let candidates = await MediaLibraryService.fetchSongs()
        let candidateIDs = Set(candidates.compactMap(\.mediaLibraryID))

        do {
            let existingSongs = try fetchSongs()
            let existingMediaSongs = existingSongs.filter { $0.source == .mediaLibrary }
            let canonicalMediaSongs = try canonicalMediaLibrarySongs(existingMediaSongs)
            let existingByMediaID = canonicalMediaSongs.songsByID
            let duplicateSongs = canonicalMediaSongs.duplicates
            var existingMediaIDs = Set(existingSongs.compactMap(\.mediaLibraryID))
            var existingKeys = Set(existingSongs.map(\.matchKey))
            var importedCount = 0
            var updatedCount = 0

            for (index, candidate) in candidates.enumerated() {
                if let mediaID = candidate.mediaLibraryID,
                   let existing = existingByMediaID[mediaID] {
                    importProgress = ImportProgress(
                        title: "正在同步 \(candidate.title)",
                        completed: index,
                        total: candidates.count,
                        artworkData: existing.artworkData
                    )
                    if update(existing, from: candidate) {
                        updatedCount += 1
                    }
                    if existing.artworkData == nil {
                        attachArtwork(to: existing, mediaID: mediaID)
                    }
                } else {
                    var candidate = candidate
                    if candidate.artworkData == nil,
                       let mediaID = candidate.mediaLibraryID {
                        candidate.artworkData = MediaLibraryService.artworkData(
                            forPersistentID: mediaID
                        )
                    }
                    importProgress = ImportProgress(
                        title: "正在同步 \(candidate.title)",
                        completed: index,
                        total: candidates.count,
                        artworkData: candidate.artworkData
                    )
                    let candidateSong = makeSong(
                        from: candidate,
                        existingMediaIDs: &existingMediaIDs,
                        existingKeys: &existingKeys
                    )
                    if let song = candidateSong {
                        if let mediaID = candidate.mediaLibraryID {
                            attachArtwork(to: song, mediaID: mediaID)
                        }
                        context.insert(song)
                        importedCount += 1
                    }
                }
                if index.isMultiple(of: 20) {
                    try save()
                    await Task.yield()
                }
            }

            let missingSongs = existingMediaSongs.filter { song in
                guard let mediaID = song.mediaLibraryID else { return false }
                return !candidateIDs.contains(mediaID)
            }
            let removedSongs = Song.uniqueList(missingSongs + duplicateSongs)
            if !removedSongs.isEmpty {
                onMediaLibrarySongsDeleted?(removedSongs)
                for song in removedSongs {
                    ArtworkImageCache.shared.remove(songID: song.id)
                    context.delete(song)
                }
            }
            try save()
            noticeMessage = removedSongs.isEmpty
                ? "新增 \(importedCount) 首，更新 \(updatedCount) 首"
                : "新增 \(importedCount) 首，更新 \(updatedCount) 首，移除 \(removedSongs.count) 首"
            AppLog.log("Media library sync finished, new=\(importedCount), updated=\(updatedCount)")
            await runPostImportMaintenance()
        } catch {
            present(error, title: "同步媒体库失败")
        }
    }

    private func attachArtwork(to song: Song, mediaID: String) {
        guard let data = MediaLibraryService.artworkData(forPersistentID: mediaID) else { return }
        ArtworkImageCache.shared.remove(songID: song.id)
        song.artworkData = data
        song.modifiedAt = Date()
    }

    /// Marks a song as recently changed, for example after lyrics were imported.
    func touch(_ song: Song) {
        song.modifiedAt = Date()
        try? save()
    }

    private func canonicalMediaLibrarySongs(
        _ songs: [Song]
    ) throws -> (songsByID: [String: Song], duplicates: [Song]) {
        var songsByID: [String: Song] = [:]
        var duplicates: [Song] = []

        for song in songs {
            guard let mediaID = song.mediaLibraryID else { continue }
            guard let existing = songsByID[mediaID] else {
                songsByID[mediaID] = song
                continue
            }

            let canonical = preferredMediaLibrarySong(existing, song)
            let duplicate = canonical.id == existing.id ? song : existing
            mergeMediaLibrarySong(duplicate, into: canonical)
            try migratePlaylistReferences(from: duplicate, to: canonical)
            songsByID[mediaID] = canonical
            duplicates.append(duplicate)
        }

        return (songsByID, duplicates)
    }

    private func preferredMediaLibrarySong(_ lhs: Song, _ rhs: Song) -> Song {
        if lhs.isFavorite != rhs.isFavorite {
            return lhs.isFavorite ? lhs : rhs
        }
        if (lhs.artworkData != nil) != (rhs.artworkData != nil) {
            return lhs.artworkData != nil ? lhs : rhs
        }
        if lhs.lastPlayedAt != rhs.lastPlayedAt {
            return (lhs.lastPlayedAt ?? .distantPast) > (rhs.lastPlayedAt ?? .distantPast)
                ? lhs
                : rhs
        }
        if lhs.playCount != rhs.playCount {
            return lhs.playCount > rhs.playCount ? lhs : rhs
        }
        return lhs.dateAdded <= rhs.dateAdded ? lhs : rhs
    }

    private func mergeMediaLibrarySong(_ duplicate: Song, into canonical: Song) {
        canonical.isFavorite = canonical.isFavorite || duplicate.isFavorite
        canonical.playCount += duplicate.playCount
        if (duplicate.lastPlayedAt ?? .distantPast) > (canonical.lastPlayedAt ?? .distantPast) {
            canonical.lastPlayedAt = duplicate.lastPlayedAt
            canonical.lastPosition = duplicate.lastPosition
        }
        if canonical.artworkData == nil {
            canonical.artworkData = duplicate.artworkData
        }
        if canonical.embeddedLyrics?.isEmpty != false {
            canonical.embeddedLyrics = duplicate.embeddedLyrics
        }
        canonical.isUnavailable = canonical.isUnavailable && duplicate.isUnavailable
    }

    private func migratePlaylistReferences(from duplicate: Song, to canonical: Song) throws {
        for playlist in try fetchPlaylists() {
            let duplicateItems = playlist.items.filter { $0.song?.id == duplicate.id }
            guard !duplicateItems.isEmpty else { continue }

            var hasCanonicalItem = playlist.items.contains { $0.song?.id == canonical.id }
            for item in duplicateItems {
                if hasCanonicalItem {
                    playlist.items.removeAll { $0.id == item.id }
                    context.delete(item)
                } else {
                    item.song = canonical
                    hasCanonicalItem = true
                }
            }
            normalizePositions(in: playlist)
            playlist.updatedAt = Date()
        }
    }

    private func update(_ song: Song, from candidate: ImportedSongCandidate) -> Bool {
        var changed = false
        // Verified tags were read from the file itself; the system's version of
        // them may be decoded with the wrong charset, so keep ours.
        if song.metadataCheckedAt == nil {
            if song.title != candidate.title {
                song.title = candidate.title
                changed = true
            }
            if song.artist != candidate.artist {
                song.artist = candidate.artist
                changed = true
            }
            if song.album != candidate.album {
                song.album = candidate.album
                changed = true
            }
        }
        if abs(song.duration - candidate.duration) > 0.5 {
            song.duration = candidate.duration
            changed = true
        }
        if let artwork = candidate.artworkData, song.artworkData != artwork {
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = artwork
            changed = true
        }
        if let lyrics = candidate.embeddedLyrics, song.embeddedLyrics != lyrics {
            song.embeddedLyrics = lyrics
            changed = true
        }
        if song.isUnavailable != candidate.isUnavailable {
            song.isUnavailable = candidate.isUnavailable
            changed = true
        }
        if changed {
            song.modifiedAt = Date()
        }
        return changed
    }

    func removeSongs(_ songs: [Song], from playlist: Playlist) {
        let songIDs = Set(songs.map(\.id))
        let items = playlist.items.filter { item in
            guard let songID = item.song?.id else { return false }
            return songIDs.contains(songID)
        }
        for item in items {
            playlist.items.removeAll { $0.id == item.id }
            context.delete(item)
        }
        normalizePositions(in: playlist)
        playlist.updatedAt = Date()
        try? save()
    }

    func removePlaylistItems(_ items: [PlaylistItem], from playlist: Playlist) {
        let ids = Set(items.map(\.id))
        for item in items {
            playlist.items.removeAll { $0.id == item.id }
            context.delete(item)
        }
        _ = ids
        normalizePositions(in: playlist)
        playlist.updatedAt = Date()
        try? save()
    }

    func deleteSongs(_ songs: [Song]) {
        let playlists = (try? fetchPlaylists()) ?? []
        for song in songs {
            for playlist in playlists {
                let matchingItems = playlist.items.filter { $0.song?.id == song.id }
                for item in matchingItems {
                    playlist.items.removeAll { $0.id == item.id }
                    context.delete(item)
                }
                normalizePositions(in: playlist)
            }
            if let localURL = song.localURL {
                try? FileManager.default.removeItem(at: localURL)
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            context.delete(song)
        }
        try? save()
    }

    /// Playback progress is intentionally not stored anymore: every playback
    /// starts from the beginning of the song.
    func updatePlaybackState(for song: Song, completed: Bool = false) {
        song.lastPosition = 0
        song.lastPlayedAt = Date()
        if completed {
            song.playCount += 1
        }
        try? save()
    }

    /// Records that the song has been listened to without writing on every
    /// playback tick.
    func markPlayed(_ song: Song) {
        song.lastPosition = 0
        song.lastPlayedAt = Date()
        try? save()
    }

    func exportFavorites() throws -> Data {
        let favorites = try fetchSongs()
            .filter(\.isFavorite)
            .map(PortableTrack.init)
        let envelope = LibraryTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            favorites: favorites,
            playlists: nil
        )
        return try TransferService.encode(envelope)
    }

    func exportPlaylists() throws -> Data {
        let playlists = try fetchPlaylists().map { playlist in
            PortablePlaylist(
                name: playlist.name,
                tracks: playlist.orderedSongs.map(PortableTrack.init)
            )
        }
        let envelope = LibraryTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            favorites: nil,
            playlists: playlists
        )
        return try TransferService.encode(envelope)
    }

    func exportPlaylist(_ playlist: Playlist) throws -> Data {
        let envelope = LibraryTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            favorites: nil,
            playlists: [
                PortablePlaylist(
                    name: playlist.name,
                    tracks: playlist.orderedSongs.map(PortableTrack.init)
                )
            ]
        )
        return try TransferService.encode(envelope)
    }

    @discardableResult
    func importFavorites(from data: Data) -> Int {
        do {
            let envelope = try TransferService.decode(LibraryTransferEnvelope.self, from: data)
            let existingSongs = try fetchSongs()
            let matched = match(tracks: envelope.favorites ?? [], in: existingSongs)
            setFavorite(matched, favorite: true)
            noticeMessage = "已合并 \(matched.count) 首喜爱歌曲，未找到的歌曲已跳过"
            return matched.count
        } catch {
            present(error, title: "导入喜爱歌单失败")
            return 0
        }
    }

    @discardableResult
    func importPlaylists(from data: Data) -> Int {
        do {
            let envelope = try TransferService.decode(LibraryTransferEnvelope.self, from: data)
            let existingSongs = try fetchSongs()
            let existingPlaylists = try fetchPlaylists()
            var importedPlaylistCount = 0

            for portable in envelope.playlists ?? [] {
                let name = normalizePlaylistName(portable.name)
                guard !name.isEmpty else { continue }

                let playlist: Playlist
                if let existing = existingPlaylists.first(where: {
                    $0.name.caseInsensitiveCompare(name) == .orderedSame
                }) {
                    playlist = existing
                } else {
                    playlist = Playlist(name: name)
                    context.insert(playlist)
                }

                let matchedSongs = match(tracks: portable.tracks, in: existingSongs)
                addSongs(matchedSongs, to: playlist)
                importedPlaylistCount += 1
            }

            try save()
            noticeMessage = "已合并 \(importedPlaylistCount) 个歌单，未找到的歌曲已跳过"
            return importedPlaylistCount
        } catch {
            present(error, title: "导入歌单失败")
            return 0
        }
    }

    func exportSettings(_ settings: AppSettings) throws -> Data {
        let envelope = SettingsTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            settings: settings.snapshot()
        )
        return try TransferService.encode(envelope)
    }

    func importSettings(from data: Data, settings: AppSettings) {
        do {
            let envelope = try TransferService.decode(SettingsTransferEnvelope.self, from: data)
            settings.apply(envelope.settings)
            noticeMessage = "设置已导入"
        } catch {
            present(error, title: "导入设置失败")
        }
    }

    func clearNotices() {
        errorPresentation = nil
        noticeMessage = nil
    }

    private func makeSong(
        from candidate: ImportedSongCandidate,
        existingMediaIDs: inout Set<String>,
        existingKeys: inout Set<String>
    ) -> Song? {
        if let mediaLibraryID = candidate.mediaLibraryID,
           existingMediaIDs.contains(mediaLibraryID) {
            return nil
        }

        let song = Song(
            title: candidate.title,
            artist: candidate.artist,
            album: candidate.album,
            duration: candidate.duration,
            source: candidate.source,
            localPath: candidate.localPath.isEmpty ? nil : candidate.localPath,
            mediaLibraryID: candidate.mediaLibraryID,
            artworkData: candidate.artworkData,
            embeddedLyrics: candidate.embeddedLyrics,
            isUnavailable: candidate.isUnavailable
        )
        song.modifiedAt = candidate.modifiedAt ?? song.dateAdded

        if existingKeys.contains(song.matchKey) {
            if let localPath = candidate.localPath.nilIfEmpty {
                try? FileManager.default.removeItem(
                    at: AppDirectories.musicDirectory.appendingPathComponent(localPath)
                )
            }
            return nil
        }
        if let mediaLibraryID = candidate.mediaLibraryID {
            existingMediaIDs.insert(mediaLibraryID)
        }
        existingKeys.insert(song.matchKey)
        return song
    }

    private func match(tracks: [PortableTrack], in songs: [Song]) -> [Song] {
        var exact: [String: Song] = [:]
        var loose: [String: Song] = [:]
        for song in songs {
            exact[song.matchKey] = song
            loose[looseMatchKey(title: song.title, artist: song.artist)] = song
        }

        return tracks.compactMap { track in
            let exactKey = portableMatchKey(track)
            if let song = exact[exactKey] {
                return song
            }
            return loose[looseMatchKey(title: track.title, artist: track.artist)]
        }
    }

    private func portableMatchKey(_ track: PortableTrack) -> String {
        let title = track.title
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = track.artist
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let album = track.album
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = Int((track.duration * 2).rounded())
        return "\(title)|\(artist)|\(album)|\(duration)"
    }

    private func looseMatchKey(title: String, artist: String) -> String {
        let normalizedTitle = title
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedArtist = artist
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(normalizedTitle)|\(normalizedArtist)"
    }

    private func normalizePlaylistName(_ rawName: String) -> String {
        rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizePositions(in playlist: Playlist) {
        for (index, item) in playlist.orderedItems.enumerated() {
            item.position = index
        }
    }

    private func notifyFavoriteStateChanged(for songs: [Song]) {
        let songIDs = songs.map(\.id)
        guard !songIDs.isEmpty else { return }
        NotificationCenter.default.post(
            name: .favoriteStateDidChange,
            object: self,
            userInfo: [Notification.Name.favoriteChangedSongIDsKey: songIDs]
        )
    }

    private func save() throws {
        if context.hasChanges {
            try context.save()
        }
    }

    private func present(_ error: Error, title: String) {
        AppLog.log("\(title): \(error.localizedDescription)")
        errorPresentation = AppErrorPresentation(
            title: title,
            message: error.localizedDescription
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, count > size else { return [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
