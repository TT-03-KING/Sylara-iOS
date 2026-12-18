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
    /// The current toast. Always set through `notify(_:)` so every notice gets a
    /// unique identity and therefore its own auto-dismiss timer.
    private(set) var notice: NoticeMessage?
    @ObservationIgnored private var noticeToken = 0
    /// Bumped whenever a stored value that participates in song ordering
    /// changes. Views observe it to rebuild their cached sort without having to
    /// re-sort on every redraw.
    private(set) var sortRevision = 0

    /// True while a system media library sync is running.
    ///
    /// The sync is started from a button and takes tens of seconds on a large
    /// library. Nothing stopped a second tap from starting a second concurrent
    /// sync: the log showed four "sync requested" lines in two seconds, each one
    /// re-walking the whole library and re-running tag verification. Only one sync
    /// may run at a time, and the button reads this to show progress instead.
    private(set) var isSyncingMediaLibrary = false

    /// Lets a settings screen tell the lists that their cached order is stale.
    ///
    /// The sort *mode* lives in `AppSettings`, which this store does not observe;
    /// without an explicit signal a changed sort did not reach the library until
    /// the next import happened to bump the revision.
    func noteSortPreferenceChanged() {
        sortRevision += 1
    }
    @ObservationIgnored var onMediaLibrarySongsDeleted: (([Song]) -> Void)?

    @ObservationIgnored private let context: ModelContext

    /// Start of the current import batch, used to hand out strictly increasing
    /// `dateAdded` values. Reset at the top of every import.
    @ObservationIgnored private var importBatchStart = Date()

    init(container: ModelContainer) {
        self.container = container
        // Share the SwiftUI container context so the library UI and the store
        // never disagree about inserted, updated or deleted songs.
        context = container.mainContext
        context.autosaveEnabled = true
    }

    /// Opens the library database, repairing it if it cannot be opened.
    ///
    /// A store that fails to open used to call `fatalError`, which meant a
    /// corrupted database turned into a crash on every launch with no way out
    /// short of deleting the app. The damaged store is now moved aside and a
    /// fresh one is created, so the app stays usable and the old file is still
    /// there if its contents matter.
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
            AppLog.log("Container creation failed: \(error.localizedDescription)")
            quarantineStore(named: configuration.name)
            do {
                let container = try ModelContainer(for: schema, configurations: [configuration])
                AppLog.log("Container recreated after quarantining the damaged store")
                return container
            } catch {
                // Nothing else can be tried; an in-memory store at least lets
                // the app run instead of crashing on launch.
                AppLog.log("Container recreation failed: \(error.localizedDescription)")
                let fallback = ModelConfiguration(
                    "Sylara",
                    schema: schema,
                    isStoredInMemoryOnly: true,
                    allowsSave: false
                )
                guard let container = try? ModelContainer(
                    for: schema,
                    configurations: [fallback]
                ) else {
                    fatalError("无法创建 Sylara 数据库：\(error.localizedDescription)")
                }
                // Recorded so the interface can say so out loud. Without it the
                // app runs normally and silently drops every write.
                isReadOnlyFallback = true
                return container
            }
        }
    }

    /// Persists, and tells the user when it does not stick.
    ///
    /// Every write in this store used `try?`, so a failed save left the interface
    /// showing success and the change disappeared on the next launch.
    private func persist(_ title: String) {
        do {
            try save()
        } catch {
            AppLog.log("Save failed (\(title)): \(error.localizedDescription)")
            present(error, title: title)
        }
    }

    /// For writes the user did not ask for — play counts, timestamps. A dialog
    /// here would interrupt playback for something they never see.
    private func persistQuietly(_ reason: String) {
        do {
            try save()
        } catch {
            AppLog.log("Save failed (\(reason)): \(error.localizedDescription)")
        }
    }

    /// True when the store could not be opened and everything is in memory.
    private(set) static var isReadOnlyFallback = false

    /// Moves a store file and its journal aside so a new one can be created.
    private static func quarantineStore(named name: String) {
        let fileManager = FileManager.default
        guard let support = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return
        }
        let suffix = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        for extensionName in ["store", "store-shm", "store-wal"] {
            let source = support.appendingPathComponent("\(name).\(extensionName)")
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = support.appendingPathComponent(
                "\(name)-damaged-\(suffix).\(extensionName)"
            )
            do {
                try fileManager.moveItem(at: source, to: destination)
                AppLog.log("Quarantined \(source.lastPathComponent) to \(destination.lastPathComponent)")
            } catch {
                AppLog.log(
                    "Failed to quarantine \(source.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }
    }

    /// Re-checks that imported audio is still on disk, off the launch path.
    private func refreshAvailability(of songs: [Song]) {
        for song in songs where song.source == .imported {
            let available: Bool
            if let url = song.localURL {
                available = FileManager.default.fileExists(atPath: url.path)
            } else {
                available = false
            }
            if song.isUnavailable != !available {
                song.isUnavailable = !available
            }
        }
    }

    func prepare() {
        AppLog.log("Library prepare started")
        if Self.isReadOnlyFallback {
            // Say it once, loudly. Everything else in this session appears to
            // work and is thrown away on quit.
            present(
                NSError(
                    domain: "Sylara",
                    code: -1,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "资料库无法打开，已切换到只读模式。本次运行中的收藏、歌单和导入都不会保存。"
                    ]
                ),
                title: "资料库处于只读模式"
            )
        }
        do {
            try AppDirectories.prepare()
            let songs = try fetchSongs()
            // Checking every file synchronously here meant one `stat` per song on
            // the main thread during launch — thousands of them on a large
            // library, all before the first frame.
            Task { @MainActor [weak self] in
                self?.refreshAvailability(of: songs)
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
            let needsSortMigration = UserDefaults.standard.integer(forKey: Self.sortMigrationKey)
                < Self.sortMigrationVersion
            if needsSortMigration {
                // Reads the filesystem for every imported song, so it runs off
                // the launch path. The store notifies the views through
                // `sortRevision` once it is done.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.migrateSortTimestamps(in: (try? self.fetchSongs()) ?? [])
                    try? self.save()
                    // Recorded only once the work is actually done. Setting the
                    // flag before the task ran meant a kill in between left it
                    // claiming success with the ordering still arbitrary, and
                    // nothing could ever retrigger the repair.
                    UserDefaults.standard.set(
                        Self.sortMigrationVersion,
                        forKey: Self.sortMigrationKey
                    )
                }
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
    private static let sortMigrationKey = "sylara.ios.sortMigrationVersion"
    private static let sortMigrationVersion = 2

    /// One-off repair of the timestamps behind the "recently added" sort.
    ///
    /// Two historical problems are fixed here together. Earlier versions stamped
    /// `modifiedAt` on every background maintenance pass, so the stored value
    /// said nothing about when a song was actually added; and an entire import
    /// batch was created inside one loop, so all of its rows carried the same
    /// `dateAdded`. Both made the order arbitrary. Local files get their real
    /// timestamp back; anything still tied is spread out by a millisecond so the
    /// order becomes total.
    private func migrateSortTimestamps(in songs: [Song]) {
        var repairedFiles = 0
        // 给升级前就已收藏的歌补上收藏时间：没有这一步，喜爱页的「最近收藏」
        // 会全部回落到进库时间，整份列表看起来没变。回落值与旧排序完全一致，
        // 所以升级当刻的顺序不变，之后收藏的歌才按真实时间浮上来。
        for song in songs where song.isFavorite && song.favoritedAt == nil {
            song.favoritedAt = SongSorting.addedDate(of: song)
        }
        for song in songs {
            guard song.source == .imported,
                  let url = song.localURL,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileDate = attributes[.modificationDate] as? Date else {
                continue
            }
            if song.modifiedAt != fileDate {
                song.modifiedAt = fileDate
                repairedFiles += 1
            }
        }

        // Break ties so equal timestamps can no longer be reordered by the sort
        // algorithm. Newest first, matching the sort order.
        let ordered = songs.sorted { lhs, rhs in
            let lhsDate = SongSorting.addedDate(of: lhs)
            let rhsDate = SongSorting.addedDate(of: rhs)
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var previous: Date?
        var adjusted = 0
        for song in ordered {
            let current = SongSorting.addedDate(of: song)
            if let previousDate = previous, current >= previousDate {
                // Pull this row just below the one before it so the sequence
                // stays strictly descending.
                let shifted = previousDate.addingTimeInterval(-0.001)
                song.modifiedAt = shifted
                song.dateAdded = min(song.dateAdded, shifted)
                previous = shifted
                adjusted += 1
            } else {
                previous = current
            }
        }
        AppLog.log(
            "Sort timestamp migration finished, fileDates=\(repairedFiles), deTied=\(adjusted)"
        )
        if repairedFiles > 0 || adjusted > 0 {
            sortRevision += 1
        }
    }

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
                    repaired += 1
                    AppLog.log("Repaired tags for \(song.title)")
                }
            }
            // Note: the `sortRevision` bump is deliberately *outside* this loop.
            // `repaired` is cumulative, so bumping here re-invalidated every
            // cached sort on every chunk once a single tag had been repaired —
            // hundreds of redundant full re-sorts during a large sweep.

            persistQuietly("import progress")
            importProgress = ImportProgress(
                title: "正在整理歌曲信息",
                completed: checked,
                total: total,
                artworkData: importProgress?.artworkData
            )
        }
        if repaired > 0 {
            sortRevision += 1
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
            AppLog.log("Repaired tags for \(song.title)")
            sortRevision += 1
        }
        song.metadataCheckedAt = Date()
        return changed
    }

    /// Only songs with non ASCII text can have been decoded with the wrong
    /// charset, so pure ASCII titles are skipped entirely.
    private static func needsTagCheck(_ song: Song) -> Bool {
        // An online song has no file to read tags from. Trying anyway would
        // stamp `metadataCheckedAt` on it for nothing and log a failure.
        guard song.source != .online else { return false }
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
            guard let raw = await FileImportService.artworkPayload(in: allItems) else {
                continue
            }
            // Decoding and re-encoding on the main actor stalled the import
            // overlay; the import path already moved this work off it.
            guard let compressed = await Task.detached(priority: .utility, operation: {
                FileImportService.compressArtworkForBackfill(raw)
            }).value else {
                continue
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = compressed
            filled += 1
            if filled.isMultiple(of: 8) {
                persistQuietly("artwork backfill")
            }
        }
        persistQuietly("artwork backfill")
        if filled > 0 {
            AppLog.log("Artwork backfill finished, filled=\(filled), pending=\(pending.count)")
        }
    }

    /// Loads the cover of one song right away, used when it starts playing.
    ///
    /// 歌行带有 `onlineArtworkURL` 时**绝不回填**：那个地址是显式指定的封面源
    /// （例如搜索点播命中本地拷贝时同步过来的歌曲封面），把资料库专辑图写回
    /// `artworkData` 会让小尺寸请求（wantsHiRes=false 直接返回 data）与缓存
    /// 身份（data 哈希）双双退回旧专辑图，播放页/锁屏 2048 路径却走新地址
    /// ——同首歌两种封面就是这么错开的。
    func preloadArtwork(for song: Song) {
        guard song.artworkData == nil,
              song.onlineArtworkURL == nil,
              let mediaID = song.mediaLibraryID else { return }
        Task { @MainActor [weak self] in
            guard let data = MediaLibraryService.artworkData(forPersistentID: mediaID) else {
                return
            }
            ArtworkImageCache.shared.remove(songID: song.id)
            song.artworkData = data
            self?.persistQuietly("preload artwork")
        }
    }

    /// Stores a cover fetched after the row was created.
    ///
    /// An online song gets its cover while it is being added. Rows that were
    /// added before covers were fetched have none, and a missing cover is very
    /// visible in 喜爱, so the online flow fills them in the next time it
    /// resolves the row.
    func storeArtwork(_ data: Data, for song: Song, save: Bool = true) async {
        guard song.artworkData == nil, !data.isEmpty else { return }
        // The CDN sends its original rendition. Storing it verbatim put
        // hundreds of megabytes into the database for a large online playlist;
        // the same ceiling an imported cover gets keeps that bounded.
        //
        // Resizing and re-encoding happen off the main actor. Decoding a cover
        // and re-encoding it as JPEG is tens of milliseconds of CPU, and this
        // runs once per song — on the main thread a queue prefetch became ten
        // seconds of stutter right after playback started.
        let payload = await Task.detached(priority: .utility) {
            FileImportService.compressArtworkForBackfill(data) ?? data
        }.value
        // The row may have been deleted or filled in while the compression ran.
        guard !song.isDeleted, song.artworkData == nil else { return }
        ArtworkImageCache.shared.remove(songID: song.id)
        song.artworkData = payload
        if save {
            persistQuietly("store artwork")
        }
    }

    /// Persists cover addresses and covers written with `save: false`.
    ///
    /// Filling a queue's covers one save at a time wrote the whole store twenty
    /// times in a row; the caller batches them and asks once.
    func persistArtworkChanges() {
        persistQuietly("artwork changes")
    }

    private func fillMissingArtwork() async {
        guard let songs = try? fetchSongs() else { return }
        let pending = songs.filter {
            $0.artworkData == nil && $0.mediaLibraryID != nil && $0.onlineArtworkURL == nil
        }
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
                persistQuietly("artwork fill")
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        persistQuietly("artwork fill")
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

    /// Imports files picked through the document picker.
    ///
    /// Returns nothing on purpose: the only caller is a `Task` started from a
    /// view, and a `[Song]` result would carry a non-`Sendable` model across an
    /// isolation boundary for no benefit.
    func importPickedFiles(
        _ urls: [URL],
        markFavorite: Bool = false
    ) async {
        guard !urls.isEmpty else { return }
        AppLog.log("Local import started, files=\(urls.count)")
        importBatchStart = Date()
        importProgress = ImportProgress(
            title: "正在导入歌曲",
            completed: 0,
            total: urls.count,
            artworkData: nil
        )
        defer { importProgress = nil }
        var sequence = 0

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
                        sequence: sequence,
                        existingMediaIDs: &existingMediaIDs,
                        existingKeys: &existingKeys
                    ) else {
                        continue
                    }
                    sequence += 1
                    song.isFavorite = markFavorite
                    song.favoritedAt = markFavorite ? song.dateAdded : nil
                    context.insert(song)
                    importedCount += 1
                }
                try save()
                await Task.yield()
            }

            if failedCount > 0 {
                notify("已导入 \(importedCount) 首，跳过 \(failedCount) 个无法读取的文件")
            } else {
                notify(
                    importedCount > 0
                        ? "已导入 \(importedCount) 首歌曲"
                        : "所选歌曲都已在资料库中"
                )
            }
            if importedCount > 0 {
                sortRevision += 1
            }
            // The other two import paths already did this; without it a locally
            // imported file never had its tags verified or its artwork
            // backfilled, so mojibake from a GBK-encoded tag stayed on screen
            // until the user happened to run a system-library sync.
            await runPostImportMaintenance()
        } catch {
            AppLog.log("Local import aborted: \(error.localizedDescription)")
            present(error, title: "导入歌曲失败")
        }
    }

    func importSystemMediaLibrary() async {
        AppLog.log("System media library import requested")
        importBatchStart = Date()
        importProgress = ImportProgress(title: "正在请求媒体库权限", completed: 0, total: 0)
        // One defer for the whole method. Previously the overlay was only
        // guaranteed to clear after the *second* assignment, so cancelling while
        // the permission alert was up (the task can suspend there for 20s) left
        // no feedback at all: the overlay simply vanished.
        defer { importProgress = nil }

        do {
            try await MediaLibraryService.requestAuthorization()
        } catch is CancellationError {
            AppLog.log("System media library import cancelled while requesting authorization")
            notify("已取消导入")
            return
        } catch {
            AppLog.log("System media library authorization failed: \(error.localizedDescription)")
            present(error, title: "无法访问媒体库")
            return
        }

        importProgress = ImportProgress(title: "正在扫描系统音乐", completed: 0, total: 0)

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
            var sequence = 0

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
                    sequence: sequence,
                    existingMediaIDs: &existingMediaIDs,
                    existingKeys: &existingKeys
                ) {
                    sequence += 1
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
            notify(
                importedCount > 0
                    ? "已从系统媒体库导入 \(importedCount) 首歌曲"
                    : "媒体库中的歌曲已经全部导入"
            )
            if importedCount > 0 {
                sortRevision += 1
            }
            AppLog.log("System media library import completed, imported=\(importedCount)")
            AppLog.log("Media library import artwork: \(artworkFetched)/\(importedCount)")
            await runPostImportMaintenance()
        } catch {
            AppLog.log("System media library import failed: \(error.localizedDescription)")
            present(error, title: "媒体库导入失败")
        }
    }

    /// Adds search results to the library as streamable songs.
    ///
    /// Written as a separate entry point rather than another `ImportedSongCandidate`
    /// path on purpose: an online song has no file, no size, no tag reading and
    /// no post-import maintenance, so it shares none of the import pipeline.
    ///
    /// Artwork is fetched by the caller through the closure — the store stays
    /// unaware of the online service, which keeps the dependency pointing one
    /// way (service → store) instead of both.
    @discardableResult
    func addOnlineSongs(
        _ tracks: [OnlineTrack],
        announce: Bool = true,
        fetchArtwork: Bool = true,
        artwork: (OnlineTrack) async -> Data?
    ) async -> [Song] {
        guard !tracks.isEmpty else { return [] }
        importBatchStart = Date()

        do {
            let existingSongs = try fetchSongs()
            // Keyed by provider *and* id. The provider id alone is not unique
            // across sources — two platforms happily use the same numeric id.
            var existingExternalIDs = Set(
                existingSongs.compactMap { song -> String? in
                    guard song.source == .online, let id = song.externalID else { return nil }
                    return "\(song.onlineProviderID ?? "netease"):\(id)"
                }
            )
            var existingKeys = Set(existingSongs.map(\.matchKey))
            var added: [(song: Song, track: OnlineTrack)] = []
            var skipped = 0
            var sequence = 0

            for (offset, track) in tracks.enumerated() {
                // Dedupe on the provider id first: a re-search returns the same
                // rows, and the title/artist spelling is not stable enough to
                // rely on.
                let externalKey = "\(track.providerID):\(track.externalID)"
                guard !existingExternalIDs.contains(externalKey) else {
                    skipped += 1
                    continue
                }

                let song = Song(
                    title: track.title.isEmpty ? "未知歌曲" : track.title,
                    artist: track.displayArtist,
                    album: track.displayAlbum,
                    duration: track.duration,
                    source: .online,
                    externalID: track.externalID,
                    onlineProviderID: track.providerID,
                    // Kept with the row so its cover can be fetched later, when
                    // the song starts playing and no `OnlineTrack` exists.
                    onlineArtworkURL: track.artworkURL?.absoluteString,
                    dateAdded: importTimestamp(sequence: sequence)
                )

                // A local copy of the same recording already wins: adding a
                // second row would show the song twice and split its play
                // count. The exact key includes the duration, so this only
                // rejects what is genuinely the same recording.
                if existingKeys.contains(song.matchKey) {
                    skipped += 1
                    continue
                }

                existingExternalIDs.insert(externalKey)
                existingKeys.insert(song.matchKey)
                context.insert(song)
                sequence += 1
                added.append((song, track))

                // Let the run loop breathe. A large playlist used to be inserted
                // in one uninterrupted pass, and the whole interface stopped
                // responding until it finished — which read as "the app froze
                // after I tapped a song".
                if offset % 40 == 39 {
                    await Task.yield()
                }
            }

            // Covers are fetched after every row exists, never between inserts.
            // Each `await` inside the loop above was a point where a second tap
            // could interleave between the dedupe check and its own insert, and
            // add the same track a second time.
            if fetchArtwork, added.contains(where: { $0.song.artworkData == nil }) {
                for entry in added where entry.song.artworkData == nil {
                    guard let data = await artwork(entry.track) else { continue }
                    // Same ceiling the backfill path uses, applied off the main
                    // actor: storing the CDN's original rendition put hundreds of
                    // megabytes into the database for a large playlist.
                    let payload = await Task.detached(priority: .utility) {
                        FileImportService.compressArtworkForBackfill(data) ?? data
                    }.value
                    guard !entry.song.isDeleted else { continue }
                    ArtworkImageCache.shared.remove(songID: entry.song.id)
                    entry.song.artworkData = payload
                    await Task.yield()
                }
            }

            try save()
            if !added.isEmpty {
                sortRevision += 1
            }
            // Playback adds these rows silently: a toast on every tap reads as a
            // confirmation the user did not ask for, and they are not adding
            // anything — they are playing it.
            if announce {
                notify(
                    added.isEmpty
                        ? (skipped > 0 ? "这些歌曲已经在资料库中" : "没有添加任何歌曲")
                        : "已加入 \(added.count) 首在线歌曲"
                )
            }
            AppLog.log("Online songs added: \(added.count), skipped=\(skipped)")
            return added.map { $0.song }
        } catch {
            AppLog.log("Adding online songs failed: \(error.localizedDescription)")
            present(error, title: "加入在线歌曲失败")
            return []
        }
    }

    /// Called after any favorite change that came from a UI action (row swipe,
    /// heart button, batch selection). The app wires this to the online-like
    /// sync, so every favorite entry point — not only the player's — writes
    /// 网易云「我喜欢的音乐」at the same time.
    @ObservationIgnored var onFavoriteToggled: ((Song) -> Void)?

    /// Songs the user unliked — or deleted while they were favourited — inside
    /// the last day, keyed by provider id.
    ///
    /// The cloud list lags behind a local unlike, and a deleted row is never
    /// pushed at all, so the favourite pull used to bring the same songs
    /// straight back ("deleted three duplicates, synced, they returned"). A
    /// local removal now wins for a day; liking the song again clears the
    /// entry immediately.
    @ObservationIgnored private var suppressedOnlineLikes: [String: Date] = {
        let raw = UserDefaults.standard.dictionary(forKey: LibraryStore.suppressedLikesKey) ?? [:]
        return raw.compactMapValues { value in
            (value as? Double).map { Date(timeIntervalSince1970: $0) }
        }
    }()

    private static let suppressedLikesKey = "suppressedOnlineLikes"
    private static let suppressedLikeWindow: TimeInterval = 24 * 60 * 60

    private func suppressOnlineLike(_ song: Song) {
        guard let externalID = song.externalID, !externalID.isEmpty else { return }
        suppressedOnlineLikes[externalID] = Date()
        persistSuppressedOnlineLikes()
    }

    private func clearSuppressedOnlineLike(_ song: Song) {
        guard let externalID = song.externalID,
              suppressedOnlineLikes.removeValue(forKey: externalID) != nil else { return }
        persistSuppressedOnlineLikes()
    }

    private func persistSuppressedOnlineLikes() {
        UserDefaults.standard.set(
            suppressedOnlineLikes.mapValues { $0.timeIntervalSince1970 },
            forKey: Self.suppressedLikesKey
        )
    }

    /// Drops expired entries. Without this the dictionary grows for the life of
    /// the install with ids that no longer mean anything.
    private func pruneSuppressedOnlineLikes() {
        let cutoff = Date().addingTimeInterval(-Self.suppressedLikeWindow)
        let kept = suppressedOnlineLikes.filter { $0.value > cutoff }
        guard kept.count != suppressedOnlineLikes.count else { return }
        suppressedOnlineLikes = kept
        persistSuppressedOnlineLikes()
    }

    private func isSuppressedOnlineLike(_ externalID: String) -> Bool {
        guard let at = suppressedOnlineLikes[externalID] else { return false }
        return Date().timeIntervalSince(at) < Self.suppressedLikeWindow
    }

    /// Index behind `isFavorite(_:)`. Built once per favourite change: a
    /// context menu is built for every row it belongs to, and a fetch per row
    /// is not affordable on a list of several hundred.
    @ObservationIgnored private var favoriteIndex: (ids: Set<String>, pairs: Set<String>)?

    /// Whether this online track is already one of 我喜欢的音乐.
    ///
    /// The heart lives on the local row (a like is written through to the cloud
    /// from there), so a provider id that matches a favourited row answers the
    /// question. A local copy without an id is matched by title + artist, which
    /// is how the store itself treats the same recording.
    func isFavorite(_ track: OnlineTrack) -> Bool {
        let index = favoriteIndexSnapshot()
        if !track.externalID.isEmpty, index.ids.contains(track.externalID) { return true }
        return index.pairs.contains("\(track.title)|\(track.displayArtist)")
    }

    private func favoriteIndexSnapshot() -> (ids: Set<String>, pairs: Set<String>) {
        if let favoriteIndex { return favoriteIndex }
        let songs = (try? fetchSongs()) ?? []
        let favorites = songs.filter(\.isFavorite)
        let value = (
            ids: Set(favorites.compactMap { $0.externalID }),
            pairs: Set(favorites.map { "\($0.title)|\($0.artist)" })
        )
        favoriteIndex = value
        return value
    }

    private func invalidateFavoriteIndex() {
        favoriteIndex = nil
    }

    /// Mirrors a like/unlike that was made through the online route.
    ///
    /// `OnlinePlayback.setLiked` changes the cloud only; without this the local
    /// row kept its old heart, so the menu still offered "取消收藏" after the
    /// song had just been un-collected.
    func applyOnlineLike(_ liked: Bool, externalID: String) {
        guard !externalID.isEmpty, let songs = try? fetchSongs() else { return }
        var changed = 0
        for song in songs where song.externalID == externalID && song.isFavorite != liked {
            song.isFavorite = liked
            song.favoritedAt = liked ? Date() : nil
            // 本地取消收藏也清掉云端序号：重新收藏时若云端已无这首歌，
            // 残留的旧位置会让它按早已失效的顺序排在喜爱页里。
            if !liked { song.onlineFavoriteOrder = nil }
            if liked {
                clearSuppressedOnlineLike(song)
            } else {
                suppressOnlineLike(song)
            }
            changed += 1
        }
        guard changed > 0 else { return }
        persist("保存收藏失败")
        notifyFavoriteStateChanged(for: songs.filter { $0.externalID == externalID })
    }

    func toggleFavorite(_ song: Song) {
        song.isFavorite.toggle()
        song.favoritedAt = song.isFavorite ? Date() : nil
        if !song.isFavorite { song.onlineFavoriteOrder = nil }
        persist("保存收藏失败")
        notifyFavoriteStateChanged(for: [song])
        if song.isFavorite {
            clearSuppressedOnlineLike(song)
        } else {
            suppressOnlineLike(song)
        }
        onFavoriteToggled?(song)
    }

    func setFavorite(_ songs: [Song], favorite: Bool) {
        let uniqueSongs = Song.uniqueList(songs)
        let now = Date()
        for song in uniqueSongs {
            song.isFavorite = favorite
            song.favoritedAt = favorite ? now : nil
            if !favorite { song.onlineFavoriteOrder = nil }
            if favorite {
                clearSuppressedOnlineLike(song)
            } else {
                suppressOnlineLike(song)
            }
        }
        persist("保存收藏失败")
        notifyFavoriteStateChanged(for: uniqueSongs)
        for song in uniqueSongs {
            onFavoriteToggled?(song)
        }
    }

    /// Merges the cloud "我喜欢的音乐" into the local favourites list.
    ///
    /// The pull half of favourite sync: the cloud knows a song, this device's
    /// favourites did not. The rule the user asked for and the old code broke —
    /// **one cloud song becomes one favourite row**:
    ///
    /// 1. The cloud list is folded into *groups* by title + artist first. The
    ///    same recording liked under several ids (album cut, single, live,
    ///    compilation) is one group, no matter how far apart the durations are —
    ///    an album master and a remaster can differ by half a minute, and the
    ///    15-second fold this replaces let the second version through, which
    ///    then either claimed a second local row or created a duplicate one.
    ///    That is exactly the "电脑收藏一首、手机冒出好几首同名不同专辑" bug.
    /// 2. Each group claims **at most one** local row, in strict priority:
    ///    provider id → same title/artist/album with the closest length → same
    ///    title/artist with the closest length. A row claimed by one group can
    ///    never be claimed again, so four local rips of one song no longer all
    ///    get swept into 我喜欢.
    /// 3. A group with no row here creates **one** row — but only after checking
    ///    that another group (an artist-spelling variant of the same song) has
    ///    not already brought the song in this pass, claimed or created.
    ///
    /// Nothing is ever *un*-liked by this path: a cloud list that omits a local
    /// favourite (e.g. the user liked it while offline) stays. Returns how many
    /// rows were newly marked or created.
    @discardableResult
    func mergeOnlineLiked(tracks: [OnlineTrack]) -> Int {
        guard !tracks.isEmpty else { return 0 }

        // Songs the user removed on this device stay removed: the cloud list
        // can lag behind an unlike for a while, and a deleted row was never
        // pushed at all, so without this the same songs reappear on the next
        // pull.
        pruneSuppressedOnlineLikes()
        // Renamed rather than shadowed: a local `let tracks` would be an
        // invalid redeclaration of the parameter.
        let usableTracks = tracks.filter { !isSuppressedOnlineLike($0.externalID) }

        // —— 第一步：把云端列表折叠成组。键是规范化的「标题|歌手」，O(n)。——
        var groups: [LikedGroup] = []
        var groupIndex: [String: Int] = [:]
        for track in usableTracks {
            guard !track.externalID.isEmpty else { continue }
            let key = likedGroupKey(title: track.title, artist: track.displayArtist)
            if let index = groupIndex[key] {
                groups[index].tracks.append(track)
            } else {
                groupIndex[key] = groups.count
                groups.append(LikedGroup(tracks: [track]))
            }
        }

        // ids 数组在网易云里就是“我喜欢的音乐”的收藏顺序（越靠前越新）。
        // 位置写进独立的 onlineFavoriteOrder，不再借 favoritedAt 伪装——
        // 后者是「最近一次收藏时间」，本地收藏/取消收藏都会改它，之前把顺序
        // 塞进去的结果就是本地一点红心，云端顺序立刻被真实时间戳冲乱。
        var cloudPositionByID: [String: Int] = [:]
        for (position, track) in usableTracks.enumerated() {
            if cloudPositionByID[track.externalID] == nil {
                cloudPositionByID[track.externalID] = position
            }
        }
        func cloudPosition(for group: LikedGroup) -> Int {
            group.tracks.compactMap { cloudPositionByID[$0.externalID] }.min() ?? 0
        }
        // 只改了顺序（没有新增/取消收藏）也要落盘，否则第二次拉取 changed=0
        // 时云端顺序写不进库。
        var orderChanged = false

        var changed = 0
        do {
            let all = try fetchSongs()
            // 规范化的键一次性算好：几千条云端 × 几千行本地，逐对调用
            // `sameSong`（每次四次字符串折叠）会把主线程卡住好几秒。
            var idToRow: [String: LocalLikeRow] = [:]
            var rowsByTitle: [String: [LocalLikeRow]] = [:]
            for song in all {
                let row = LocalLikeRow(
                    song: song,
                    titleKey: normalizedForMatch(song.title),
                    artistKey: normalizedForMatch(song.artist),
                    albumKey: normalizedForMatch(song.album)
                )
                if let externalID = song.externalID, !externalID.isEmpty {
                    idToRow[externalID] = row
                }
                rowsByTitle[row.titleKey, default: []].append(row)
            }

            /// 把云端列表位置写进 `onlineFavoriteOrder`，**盖到所有同歌行上**。
            /// 喜爱页展示时按「标题|歌手」去重、优先保留本地文件行；如果只给
            /// 匹配到的那一行（往往是在线行）盖章，去重后留下来的本地行就没有
            /// 顺序，最近收藏就会乱。所有同歌行盖同一个位置，无论去重留下哪行
            /// 顺序都与网易云一致。
            func applyCloudOrder(to song: Song, group: LikedGroup) {
                let position = cloudPosition(for: group)
                func stamp(_ target: Song) {
                    if target.onlineFavoriteOrder == position { return }
                    target.onlineFavoriteOrder = position
                    orderChanged = true
                }
                stamp(song)
                // 本地表里同歌的所有行（本地文件版、在线流媒体版）一起盖章。
                let titleKey = normalizedForMatch(song.title)
                let artistKey = normalizedForMatch(song.artist)
                for row in rowsByTitle[titleKey] ?? []
                    where artistKeysCompatible(row.artistKey, artistKey) && row.song.id != song.id {
                    stamp(row.song)
                }
            }

            // 已被认领的本地行：一行只能代表一组。同一首歌的几个版本各自成组
            // 时（歌手拼写有差异），第二组也不许再把别的行拉进喜爱。
            var claimed = Set<UUID>()
            // 本次合并新建的行：后续组在决定"建不建"之前也要看见它们。
            var createdSongs: [Song] = []

            for group in groups {
                let groupTitleKey = normalizedForMatch(group.title)
                let groupArtistKey = normalizedForMatch(group.artist)

                // 优先级 1：provider id 完全一致，最硬的证据。
                let idMatch = group.tracks.lazy
                    .compactMap { idToRow[$0.externalID] }
                    .first { !claimed.contains($0.song.id) }
                if let row = idMatch {
                    claimed.insert(row.song.id)
                    if !row.song.isFavorite {
                        row.song.isFavorite = true
                        changed += 1
                    }
                    applyCloudOrder(to: row.song, group: group)
                    continue
                }

                // 优先级 2 / 3：歌名 + 歌手一致（歌手必须成立，不再仅凭歌名），
                // 专辑对上的优先，其次取时长最接近的。
                let candidates = (rowsByTitle[groupTitleKey] ?? [])
                    .filter { !claimed.contains($0.song.id) }
                    .filter { artistKeysCompatible($0.artistKey, groupArtistKey) }
                if let best = bestLikedRow(in: candidates, albumKey: normalizedForMatch(group.album), group: group) {
                    claimed.insert(best.song.id)
                    if !best.song.isFavorite {
                        best.song.isFavorite = true
                        changed += 1
                    }
                    applyCloudOrder(to: best.song, group: group)
                    continue
                }

                // 云端有、本机没有。但先别急着建：同一首歌可能已经由另一组
                // （同歌不同歌手拼写的变体）带进来了——无论那组是点亮了旧行
                // 还是新建了行，这里都直接沿用，不再造出第二行同名不同专辑的
                // 记录。
                let variantRow = (rowsByTitle[groupTitleKey] ?? []).first {
                    artistKeysCompatible($0.artistKey, groupArtistKey)
                }
                let variant = variantRow?.song
                    ?? createdSongs.first {
                        normalizedForMatch($0.title) == groupTitleKey
                            && artistKeysCompatible(normalizedForMatch($0.artist), groupArtistKey)
                    }
                if let existing = variant {
                    if !existing.isFavorite {
                        existing.isFavorite = true
                        changed += 1
                    }
                    applyCloudOrder(to: existing, group: group)
                    continue
                }

                // 彻底没有：按组的首个条目（最近收藏的那条）建一行。
                let representative = group.tracks[0]
                guard importedOnlineSongs[representative.externalID] == nil else { continue }
                let song = Song(
                    title: representative.title.isEmpty ? "未知歌曲" : representative.title,
                    artist: representative.displayArtist,
                    album: representative.displayAlbum,
                    duration: representative.duration,
                    source: .online,
                    externalID: representative.externalID,
                    onlineProviderID: representative.providerID,
                    onlineArtworkURL: representative.artworkURL?.absoluteString,
                    dateAdded: importTimestamp(sequence: importedOnlineSongs.count)
                )
                context.insert(song)
                importedOnlineSongs[representative.externalID] = song
                song.isFavorite = true
                applyCloudOrder(to: song, group: group)
                createdSongs.append(song)
                changed += 1
            }

            if changed > 0 || orderChanged {
                persist("保存收藏失败")
                notifyFavoriteStateChanged(for: all.filter { $0.isFavorite })
                // 只改顺序（数量不变）时 favorites.count 不动，喜爱页不会自己
                // 重排。递增 revision 让已打开的页面立刻按新云端顺序刷新。
                sortRevision += 1
            }
            AppLog.log(
                "Online liked merge: \(changed) rows changed, \(orderChanged ? "order refreshed" : "order unchanged"), cloud had \(usableTracks.count) entries in \(groups.count) groups, created \(createdSongs.count), first=\(usableTracks.prefix(6).map(\.title).joined(separator: " | "))"
            )
        } catch {
            AppLog.log("Online liked merge failed: \(error.localizedDescription)")
        }
        return changed
    }

    /// 本地行在匹配时用到的一次性规范化键。
    private struct LocalLikeRow {
        let song: Song
        let titleKey: String
        let artistKey: String
        let albumKey: String
    }

    /// 云端喜欢列表折叠出的一组：同一首歌（同标题同歌手）的所有条目。
    private struct LikedGroup {
        var tracks: [OnlineTrack]

        var title: String { tracks[0].title }
        var artist: String { tracks[0].displayArtist }
        var album: String { tracks[0].displayAlbum }
    }

    /// 规范化的分组键。与 `sameSong` 的模糊匹配不同，这里必须可哈希，才能把
    /// 几千条的云端喜欢列表折成 O(n)。
    private func likedGroupKey(title: String, artist: String) -> String {
        normalizedForMatch(title) + "|" + normalizedForMatch(artist)
    }

    /// 收藏类合并（文件导入、局域网同步）进 `match` 之前的折叠：同一首歌
    /// （同标题同歌手）只保留第一条。与 `mergeOnlineLiked` 的折叠是同一条规则——
    /// 否则另一台设备导出的喜爱文件里，同一首歌的专辑版和单曲版会在本机各建
    /// 一行。歌单不走这里：歌单允许 legitimately 收录同一首歌的两个版本。
    private func foldPortableBySong(_ tracks: [PortableTrack]) -> [PortableTrack] {
        var seen = Set<String>()
        return tracks.filter { track in
            seen.insert(likedGroupKey(title: track.title, artist: track.artist)).inserted
        }
    }

    /// 歌手的兼容判断：一边为空算兼容，一边包含另一边算兼容（“周杰伦” 对
    /// “周杰伦/王菲”）。与 `sameSong` 同一套规则，只是输入已规范化。
    private func artistKeysCompatible(_ a: String, _ b: String) -> Bool {
        if a.isEmpty || b.isEmpty { return true }
        return a.contains(b) || b.contains(a)
    }

    /// 从候选行里挑出代表这一组的那一行：专辑一致者优先，其次时长最接近
    /// 组内任意条目的那行。全都没有专辑信息时退化为纯时长比较。
    private func bestLikedRow(
        in candidates: [LocalLikeRow],
        albumKey: String,
        group: LikedGroup
    ) -> LocalLikeRow? {
        guard !candidates.isEmpty else { return nil }
        func albumRank(_ row: LocalLikeRow) -> Int {
            (!albumKey.isEmpty && row.albumKey == albumKey) ? 0 : 1
        }
        func durationDistance(_ row: LocalLikeRow) -> Double {
            guard row.song.duration > 0 else { return .infinity }
            return group.tracks.map { abs($0.duration - row.song.duration) }.min() ?? .infinity
        }
        return candidates.min { a, b in
            let ra = albumRank(a), rb = albumRank(b)
            if ra != rb { return ra < rb }
            return durationDistance(a) < durationDistance(b)
        }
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
        persist("保存歌单名称失败")
    }

    func deletePlaylist(_ playlist: Playlist) {
        context.delete(playlist)
        persist("删除歌单失败")
    }

    /// Sets or clears a playlist's hand-picked cover.
    ///
    /// `nil` restores the automatic cover. Passing a song that is not in the
    /// playlist is ignored, so a stale reference from a menu cannot leave the
    /// playlist pointing at something it does not contain.
    func setPlaylistCover(_ song: Song?, for playlist: Playlist) {
        if let song {
            guard playlist.items.contains(where: { $0.song?.id == song.id }) else { return }
        }
        playlist.setCoverSong(song)
        persist("保存歌单封面失败")
    }

    /// 设置或清除相册照片封面（JPEG 压缩数据）。
    func setPlaylistCoverPhoto(_ data: Data?, for playlist: Playlist) {
        playlist.setCustomCoverData(data)
        persist("保存歌单封面失败")
    }

    func addSongs(_ songs: [Song], to playlist: Playlist) {
        let inserted = insertSongs(songs, into: playlist)
        do {
            try save()
            notify(
                inserted > 0
                    ? "已加入 \(inserted) 首歌曲"
                    : "这些歌曲已经在歌单中"
            )
        } catch {
            present(error, title: "加入歌单失败")
        }
    }

    /// Inserts the songs that are not already in the playlist and leaves saving
    /// to the caller. Batch imports can then add many playlists without a save
    /// and a toast for every one of them.
    @discardableResult
    private func insertSongs(_ songs: [Song], into playlist: Playlist) -> Int {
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
        return inserted
    }

    func syncSystemMediaLibrary() async {
        // A second call while one is running returns immediately. The button used
        // to be able to start several concurrent syncs, each re-inserting the
        // library and re-running the tag sweep, which is what made leaving the
        // settings screen feel stuck.
        guard !isSyncingMediaLibrary else {
            AppLog.log("System media library sync ignored, one is already running")
            return
        }
        isSyncingMediaLibrary = true
        defer { isSyncingMediaLibrary = false }

        AppLog.log("System media library sync requested")
        importBatchStart = Date()
        importProgress = ImportProgress(title: "正在请求媒体库权限", completed: 0, total: 0)
        // Same single-defer shape as the import path above.
        defer { importProgress = nil }

        do {
            try await MediaLibraryService.requestAuthorization()
        } catch is CancellationError {
            AppLog.log("System media library sync cancelled while requesting authorization")
            notify("已取消同步")
            return
        } catch {
            present(error, title: "无法访问媒体库")
            return
        }

        importProgress = ImportProgress(title: "正在扫描系统音乐", completed: 0, total: 0)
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
            var sequence = 0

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
                        sequence: sequence,
                        existingMediaIDs: &existingMediaIDs,
                        existingKeys: &existingKeys
                    )
                    if let song = candidateSong {
                        sequence += 1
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
                removeSongReferences(
                    ids: Set(removedSongs.map(\.id)),
                    in: (try? fetchPlaylists()) ?? []
                )
                for song in removedSongs {
                    ArtworkImageCache.shared.remove(songID: song.id)
                    context.delete(song)
                }
            }
            try save()
            notify(
                removedSongs.isEmpty
                    ? "新增 \(importedCount) 首，更新 \(updatedCount) 首"
                    : "新增 \(importedCount) 首，更新 \(updatedCount) 首，移除 \(removedSongs.count) 首"
            )
            if importedCount > 0 || updatedCount > 0 || !removedSongs.isEmpty {
                sortRevision += 1
            }
            AppLog.log("Media library sync finished, new=\(importedCount), updated=\(updatedCount)")
            await runPostImportMaintenance()
        } catch {
            present(error, title: "同步媒体库失败")
        }
    }

    private func attachArtwork(to song: Song, mediaID: String) {
        // 带在线封面地址的行不回填（见 preloadArtwork 的说明）。
        guard song.onlineArtworkURL == nil,
              let data = MediaLibraryService.artworkData(forPersistentID: mediaID) else { return }
        ArtworkImageCache.shared.remove(songID: song.id)
        song.artworkData = data
    }

    /// Kept for callers that only changed presentation-adjacent data. It no
    /// longer stamps `modifiedAt`, which now holds the file's own timestamp and
    /// backs the "recently added" sort.
    func touch(_ song: Song) {
        persistQuietly("touch")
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
            // The hand-picked cover is migrated first and outside the guard below:
            // a playlist can have its cover set to a song it no longer lists, and
            // the guard skips playlists with no duplicate item.
            if playlist.coverSongID == duplicate.id {
                playlist.coverSongID = canonical.id
                playlist.updatedAt = Date()
            }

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
        // Only a value the source actually knows about is copied across, so a
        // sync never wipes the timestamp that the "recently added" sort relies
        // on. Maintenance passes (tag repair, artwork backfill) deliberately
        // leave it untouched as well.
        if let candidateDate = candidate.modifiedAt, song.modifiedAt != candidateDate {
            song.modifiedAt = candidateDate
            changed = true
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
        // The cover must be a song the playlist still contains, otherwise it falls
        // back to the automatic cover on its own.
        if let coverSongID = playlist.coverSongID, songIDs.contains(coverSongID) {
            playlist.coverSongID = nil
        }
        normalizePositions(in: playlist)
        playlist.updatedAt = Date()
        persist("保存歌单失败")
    }

    /// Moves songs within a playlist to match a new manual order.
    ///
    /// `orderedSongIDs` is the playlist's songs in the order the user arranged
    /// them, which after a drag is the old list with one row moved. Positions are
    /// rewritten from that order and renumbered, so the manual sort immediately
    /// reflects the drag.
    func moveSongs(in playlist: Playlist, toOrder orderedSongIDs: [UUID]) {
        let itemBySongID = Dictionary(
            playlist.items.compactMap { item -> (UUID, PlaylistItem)? in
                guard let songID = item.song?.id else { return nil }
                return (songID, item)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var position = 0
        for songID in orderedSongIDs {
            guard let item = itemBySongID[songID] else { continue }
            item.position = position
            // `position` alone decides the order; `addedAt` is left untouched so
            // the "最近添加" sort still means when the song was added.
            position += 1
        }
        playlist.updatedAt = Date()
        persist("保存歌单失败")
    }

    func removePlaylistItems(_ items: [PlaylistItem], from playlist: Playlist) {
        // Only touch items that really belong to this playlist. The check was
        // missing, so passing items from another playlist deleted them outright —
        // `context.delete` removes the object from the store regardless of which
        // playlist's array it was removed from.
        let ids = Set(items.map(\.id))
        // One pass, not a `removeAll` per item.
        playlist.items.removeAll { item in
            guard ids.contains(item.id) else { return false }
            context.delete(item)
            return true
        }
        normalizePositions(in: playlist)
        playlist.updatedAt = Date()
        persist("保存歌单失败")
    }

    /// Removes songs from Sylara.
    ///
    /// Imported songs own their audio, so the file in the sandbox goes with them.
    /// Media-library songs are references to content the system owns: iOS gives
    /// third-party apps no way to delete from the user's library, so only the
    /// reference is dropped and the original stays where it is. Callers word
    /// their UI around that difference rather than promising a deletion.
    func deleteSongs(_ songs: [Song]) {
        let playlists = (try? fetchPlaylists()) ?? []
        let ids = Set(songs.map(\.id))

        // A deleted favourite must not be pulled back from the cloud. Deleting
        // is not an "unlike" as far as the server is concerned, so the id is
        // remembered here instead of being pushed.
        for song in songs where song.isFavorite {
            suppressOnlineLike(song)
        }
        invalidateFavoriteIndex()

        // Files are noted now and removed after the rows are persisted. The other
        // order is how a failed save left the app with songs whose audio was
        // already gone — grey, unplayable rows that only a rescan could clear.
        let filesToDelete: [URL] = songs.compactMap { $0.ownsAudioFile ? $0.localURL : nil }
        let removedReferences = songs.filter { !$0.ownsAudioFile }.count

        removeSongReferences(ids: ids, in: playlists)

        for song in songs {
            ArtworkImageCache.shared.remove(songID: song.id)
            context.delete(song)
        }

        do {
            try save()
        } catch {
            present(error, title: "删除失败")
            return
        }

        var deletedFiles = 0
        for url in filesToDelete {
            do {
                try FileManager.default.removeItem(at: url)
                deletedFiles += 1
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                AppLog.log("Audio file already absent: \(url.lastPathComponent)")
            } catch {
                AppLog.log("Failed to delete audio: \(error.localizedDescription)")
            }
        }
        AppLog.log(
            "Delete finished, removed=\(songs.count), files=\(deletedFiles), references=\(removedReferences)"
        )
    }

    /// Drops playlist entries that point at songs which no longer exist.
    ///
    /// Both the user-initiated delete and the system-library sync end up here.
    /// They used to differ: the sync deleted the songs and left every playlist
    /// entry behind as an orphan row, which `orderedSongs` hid but the store kept
    /// growing.
    private func removeSongReferences(ids: Set<UUID>, in playlists: [Playlist]) {
        guard !ids.isEmpty else { return }
        for playlist in playlists {
            playlist.items.removeAll { item in
                guard let songID = item.song?.id, ids.contains(songID) else { return false }
                context.delete(item)
                return true
            }
            if let cover = playlist.coverSongID, ids.contains(cover) {
                playlist.coverSongID = nil
                playlist.updatedAt = Date()
            }
            normalizePositions(in: playlist)
        }
    }

    /// Removes every song, favorite and playlist. Imported audio files go with
    /// their songs; media-library rows only drop Sylara's reference, exactly as
    /// the per-song delete does. The caller resets the player before calling this
    /// so nothing keeps a deleted Song on screen.
    func clearAllLibraryContent() {
        let songs = (try? fetchSongs()) ?? []
        deleteSongs(songs)
        let playlists = (try? fetchPlaylists()) ?? []
        for playlist in playlists {
            context.delete(playlist)
        }
        persist("清空资料库失败")
        sortRevision += 1
    }

    /// Playback progress is intentionally not stored anymore: every playback
    /// starts from the beginning of the song.
    func updatePlaybackState(for song: Song, completed: Bool = false) {
        song.lastPosition = 0
        song.lastPlayedAt = Date()
        if completed {
            song.playCount += 1
        }
        persistQuietly("playback state")
    }

    /// Records that the song has been listened to without writing on every
    /// playback tick.
    ///
    /// `lastPosition` is written as zero here as well. Playback never resumes from
    /// it — a stored position that had drifted from the player's own clock used to
    /// make songs open part-way through — so the field is kept clear rather than
    /// left holding a value nothing reads.
    func markPlayed(_ song: Song) {
        song.lastPlayedAt = Date()
        song.lastPosition = 0
        // 暂停点击不该等一次 SwiftData save。状态已写入模型，持久化放到下一
        // 个 main-actor 任务，点按的响应路径先返回。
        Task { @MainActor in
            persistQuietly("mark played")
        }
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
        let playlists = try fetchPlaylists().map { portablePlaylist(from: $0) }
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
            playlists: [portablePlaylist(from: playlist)]
        )
        return try TransferService.encode(envelope)
    }

    /// Exports every favorite and playlist in one file. Audio is not included:
    /// the transfer format identifies songs by title, artist, album and duration,
    /// so a fresh install can match them against its own imported files.
    func exportLibraryCollections() throws -> Data {
        let favorites = try fetchSongs()
            .filter(\.isFavorite)
            .map(PortableTrack.init)
        let playlists = try fetchPlaylists().map { portablePlaylist(from: $0) }
        let envelope = LibraryTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            favorites: favorites,
            playlists: playlists
        )
        return try TransferService.encode(envelope)
    }

    private func portablePlaylist(from playlist: Playlist) -> PortablePlaylist {
        let songs = playlist.orderedSongs
        return PortablePlaylist(
            name: playlist.name,
            tracks: songs.map(PortableTrack.init),
            coverTrack: songs.first { $0.id == playlist.coverSongID }
                .map(PortableTrack.init)
        )
    }

    @discardableResult
    func importFavorites(from data: Data) -> Int {
        do {
            let envelope = try TransferService.decode(LibraryTransferEnvelope.self, from: data)
            let existingSongs = try fetchSongs()
            let matched = match(tracks: foldPortableBySong(envelope.favorites ?? []), in: existingSongs)
            setFavorite(matched, favorite: true)
            notify("已合并 \(matched.count) 首喜爱歌曲，未找到的歌曲已跳过")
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
            let importedPlaylistCount = try mergePlaylists(
                envelope.playlists ?? [],
                using: existingSongs
            )
            try save()
            notify("已合并 \(importedPlaylistCount) 个歌单，未找到的歌曲已跳过")
            return importedPlaylistCount
        } catch {
            present(error, title: "导入歌单失败")
            return 0
        }
    }

    /// Restores favorites and playlists from the single file written by
    /// exportLibraryCollections. Playlists merge by name (the same rule as the
    /// playlist-only import), and songs match the current library by metadata.
    func importLibraryCollections(from data: Data) {
        // Cleared per import: a row rebuilt for one playlist must be reused by
        // the next, or the same song would be inserted once per playlist.
        importedOnlineSongs = [:]
        defer { importedOnlineSongs = [:] }
        do {
            let envelope = try TransferService.decode(LibraryTransferEnvelope.self, from: data)
            guard envelope.favorites != nil || envelope.playlists != nil else {
                throw LibraryTransferError.noCollections
            }

            let existingSongs = try fetchSongs()
            let favorites = match(tracks: foldPortableBySong(envelope.favorites ?? []), in: existingSongs)
            setFavorite(favorites, favorite: true)
            let playlistCount = try mergePlaylists(
                envelope.playlists ?? [],
                using: existingSongs
            )
            try save()
            notify(
                "已导入 \(favorites.count) 首喜爱歌曲、\(playlistCount) 个歌单，"
                    + "未找到的歌曲已跳过"
            )
        } catch {
            present(error, title: "导入歌单与喜爱失败")
        }
    }

    private func mergePlaylists(
        _ portablePlaylists: [PortablePlaylist],
        using existingSongs: [Song]
    ) throws -> Int {
        let existingPlaylists = try fetchPlaylists()
        var importedPlaylistCount = 0

        for portable in portablePlaylists {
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
            insertSongs(matchedSongs, into: playlist)
            // Only fills a gap. An imported file used to overwrite a cover the
            // user picked on this device, with no way back.
            if playlist.coverSongID == nil,
               let coverTrack = portable.coverTrack,
               let coverSong = match(tracks: [coverTrack], in: matchedSongs).first {
                playlist.coverSongID = coverSong.id
            }
            importedPlaylistCount += 1
        }
        return importedPlaylistCount
    }

    /// `accounts` are passed in rather than read here: the store has no business
    /// knowing about the online session, and the export screen is where the user
    /// is told the file will carry their logins.
    func exportSettings(
        _ settings: AppSettings,
        accounts: [PortableOnlineAccount] = []
    ) throws -> Data {
        var snapshot = settings.snapshot()
        let usable = accounts.filter { !$0.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        snapshot.onlineAccounts = usable.isEmpty ? nil : usable
        // The old single-cookie field is filled with the content account as well,
        // so a file exported here still signs an older build in. Both fields are
        // read on import, and the newer one wins when both are present.
        let content = usable.first { $0.isContent } ?? usable.first
        let legacy = content?.cookie.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        snapshot.onlineSessionCookie = legacy.isEmpty ? nil : legacy
        let envelope = SettingsTransferEnvelope(
            formatVersion: 1,
            exportedAt: Date(),
            settings: snapshot
        )
        return try TransferService.encode(envelope)
    }

    func importSettings(
        from data: Data,
        settings: AppSettings,
        onOnlineAccounts: (([PortableOnlineAccount]) -> Void)? = nil
    ) {
        do {
            let envelope = try TransferService.decode(SettingsTransferEnvelope.self, from: data)
            settings.apply(envelope.settings)
            let accounts = Self.importedAccounts(from: envelope.settings)
            // Restoring a session is worth its own confirmation: whether the
            // file carried one changes what the user just got back.
            if accounts.isEmpty {
                notify("设置已导入")
            } else {
                onOnlineAccounts?(accounts)
                notify("设置与账号已导入")
            }
        } catch {
            present(error, title: "导入设置失败")
        }
    }

    /// Accounts carried by a file, whichever shape wrote them.
    ///
    /// `onlineAccounts` is the current shape; `onlineSessionCookie` is the single
    /// account older files carry. They are never merged — an export writes both,
    /// and merging would restore the same account twice.
    private static func importedAccounts(
        from snapshot: AppSettingsSnapshot
    ) -> [PortableOnlineAccount] {
        if let list = snapshot.onlineAccounts, !list.isEmpty {
            return list.filter { !$0.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if let cookie = snapshot.onlineSessionCookie,
           !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [
                PortableOnlineAccount(
                    cookie: cookie,
                    nickname: "",
                    userID: 0,
                    vipLevel: NeteaseVipLevel.none.rawValue,
                    vipExpireTime: nil,
                    isContent: true,
                    isPlayback: true
                )
            ]
        }
        return []
    }

    /// Shows a toast. The single entry point for every transient confirmation,
    /// so the identity/token bookkeeping cannot be forgotten at a call site.
    func notify(_ text: String) {
        noticeToken += 1
        notice = NoticeMessage(text: text, token: noticeToken)
    }

    /// Hides the toast, but only if it is still the one the caller was showing.
    /// Without the token check, a timer from an older notice could dismiss a
    /// newer one that replaced it — the newer toast would vanish early.
    func dismissNotice(token: Int) {
        guard notice?.token == token else { return }
        notice = nil
    }

    func clearNotices() {
        errorPresentation = nil
        notice = nil
    }

    /// Builds a song row from an import candidate.
    ///
    /// `sequence` gives the batch a strictly increasing `dateAdded`. Every row
    /// used to call `Date()` inside the same tight loop, so a whole import
    /// shared one timestamp and the unstable sort was free to reorder them on
    /// every redraw.
    private func makeSong(
        from candidate: ImportedSongCandidate,
        sequence: Int,
        existingMediaIDs: inout Set<String>,
        existingKeys: inout Set<String>
    ) -> Song? {
        // Anything that is rejected below must not leave its copied audio file
        // behind in the sandbox.
        func discardImportedFile() {
            guard let localPath = candidate.localPath.nilIfEmpty else { return }
            try? FileManager.default.removeItem(
                at: AppDirectories.musicDirectory.appendingPathComponent(localPath)
            )
        }

        if let mediaLibraryID = candidate.mediaLibraryID,
           existingMediaIDs.contains(mediaLibraryID) {
            discardImportedFile()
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
            isUnavailable: candidate.isUnavailable,
            dateAdded: importTimestamp(sequence: sequence),
            modifiedAt: candidate.modifiedAt
        )

        if existingKeys.contains(song.matchKey) {
            discardImportedFile()
            return nil
        }
        if let mediaLibraryID = candidate.mediaLibraryID {
            existingMediaIDs.insert(mediaLibraryID)
        }
        existingKeys.insert(song.matchKey)
        return song
    }

    /// One millisecond apart per row, counting backwards from now, so the first
    /// row of a batch is the newest and the order is total rather than relying
    /// on `Date()`'s resolution.
    private func importTimestamp(sequence: Int) -> Date {
        let base = importBatchStart
        return base.addingTimeInterval(-Double(sequence) * 0.001)
    }

    /// Online rows rebuilt during the current import, keyed by provider id.
    private var importedOnlineSongs: [String: Song] = [:]

    private func match(tracks: [PortableTrack], in songs: [Song]) -> [Song] {
        var exact: [String: Song] = [:]
        var loose: [String: Song] = [:]
        for song in songs {
            exact[song.matchKey] = song
            loose[looseMatchKey(title: song.title, artist: song.artist)] = song
        }

        var matched: [Song] = []
        var known = songs
        for track in tracks {
            let exactKey = portableMatchKey(track)
            if let song = exact[exactKey] ?? loose[looseMatchKey(title: track.title, artist: track.artist)] {
                matched.append(song)
                continue
            }
            // Same recording, different tags. The other device may spell the
            // artist or the album differently (a local rip versus a tagged
            // import), and requiring both to be equal used to add the same
            // song a second time. Title plus length is what survives that.
            if let song = known.first(where: {
                sameSong($0.title, $0.artist, track.title, track.artist)
            }) {
                matched.append(song)
                exact[song.matchKey] = song
                loose[looseMatchKey(title: song.title, artist: song.artist)] = song
                continue
            }
            // Not on this device. An online song can be rebuilt from its provider
            // id, which is what makes a backup meaningful across devices — its
            // audio is not part of the export and never will be.
            if let recreated = makeOnlineSong(from: track) {
                exact[recreated.matchKey] = recreated
                loose[looseMatchKey(title: recreated.title, artist: recreated.artist)] = recreated
                known.append(recreated)
                matched.append(recreated)
            }
        }
        return matched
    }

    /// Rebuilds an online row from the export, once.
    private func makeOnlineSong(from track: PortableTrack) -> Song? {
        guard let externalID = track.externalID, !externalID.isEmpty else { return nil }
        let provider = track.provider ?? "netease"

        if let already = importedOnlineSongs[externalID] { return already }

        let song = Song(
            title: track.title.isEmpty ? "未知歌曲" : track.title,
            artist: track.artist,
            album: track.album,
            duration: track.duration,
            source: .online,
            externalID: externalID,
            onlineProviderID: provider,
            onlineArtworkURL: track.artworkURL
        )
        // Keep the exporting device's "recently added" timestamp, so the
        // 同一列表同一排序 shows the same order on both devices. Missing (old
        // export) falls back to the Song default.
        if let addedAt = track.addedAt {
            song.dateAdded = addedAt
        }
        context.insert(song)
        importedOnlineSongs[externalID] = song
        return song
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

    /// One row per song, regardless of which release it came from.
    ///
    /// Title must match; the artist must merely be compatible (one string
    /// contains the other, or one side has no artist). Length and album are
    /// ignored on purpose: a song liked on several releases arrives as several
    /// ids with different lengths and albums, and all of them belong to the
    /// single row the user expects to see.
    private func sameSong(_ titleA: String, _ artistA: String, _ titleB: String, _ artistB: String) -> Bool {
        let a = normalizedForMatch(titleA)
        let b = normalizedForMatch(titleB)
        guard !a.isEmpty, a == b else { return false }
        let firstName = normalizedForMatch(artistA)
        let secondName = normalizedForMatch(artistB)
        if firstName.isEmpty || secondName.isEmpty { return true }
        return firstName.contains(secondName) || secondName.contains(firstName)
    }

    private func normalizedForMatch(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
    }

    private func normalizePlaylistName(_ rawName: String) -> String {
        // Long enough for any real name, short enough that one pasted paragraph
        // cannot break the list layout or the exported file.
        String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
    }

    private func normalizePositions(in playlist: Playlist) {
        for (index, item) in playlist.orderedItems.enumerated() {
            item.position = index
        }
    }

    private func notifyFavoriteStateChanged(for songs: [Song]) {
        invalidateFavoriteIndex()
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

private enum LibraryTransferError: LocalizedError {
    case noCollections

    var errorDescription: String? {
        "这个文件里没有歌单或喜爱数据。"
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
