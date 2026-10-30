import Foundation
import Observation
import AVFoundation

/// Where a lyrics document came from. User supplied lyrics always override
/// whatever is embedded inside the audio file.
enum LyricsOrigin {
    case imported
    case adjacentFile
    case storedMetadata
    case embeddedMetadata
    case mediaLibrary

    var label: String {
        switch self {
        case .imported:
            return "imported"
        case .adjacentFile:
            return "lrcFile"
        case .storedMetadata:
            return "libraryMetadata"
        case .embeddedMetadata:
            return "embeddedMetadata"
        case .mediaLibrary:
            return "mediaLibrary"
        }
    }
}

@MainActor
@Observable
final class LyricsService {
    @ObservationIgnored private var memoryCache: [UUID: LyricsDocument] = [:]
    /// When a "no lyrics" result was cached. A negative result can become stale
    /// on its own — an LRC that arrives later, or an iCloud file that finishes
    /// downloading — so it is not cached forever.
    @ObservationIgnored private var emptyCacheDates: [UUID: Date] = [:]
    /// The instrumented (word-timed) lyrics text found for a song, or nil once the
    /// search has come up empty. Checking for one means opening the audio file, so
    /// the answer is kept for the session.
    @ObservationIgnored private var wordTimedCache: [UUID: String] = [:]
    @ObservationIgnored private var wordTimedMisses: Set<UUID> = []
    private static let emptyCacheLifetime: TimeInterval = 300

    func lyrics(for song: Song) async -> LyricsDocument {
        if let cached = memoryCache[song.id] {
            if !cached.lines.isEmpty {
                return cached
            }
            if let cachedAt = emptyCacheDates[song.id],
               Date().timeIntervalSince(cachedAt) < Self.emptyCacheLifetime {
                return cached
            }
            // Stale negative result: fall through and look again.
            memoryCache.removeValue(forKey: song.id)
            emptyCacheDates.removeValue(forKey: song.id)
        }

        // Cheap sources first: lyrics imported by the user, then an LRC file
        // sitting next to the audio file, then lyrics stored in the database.
        if let document = resolve(song: song, candidates: localCandidates(for: song)) {
            cache(document, for: song.id)
            return document
        }

        // Expensive sources last: reading the audio file itself.
        var remoteCandidates: [(origin: LyricsOrigin, text: String)] = []
        if let embedded = await embeddedMetadataLyrics(for: song), !embedded.isEmpty {
            let repaired = TextDecoding.repaired(embedded)
            if repaired != song.embeddedLyrics {
                song.embeddedLyrics = repaired
            }
            remoteCandidates.append((.embeddedMetadata, repaired))
        }
        if let lyrics = mediaLibraryLyrics(for: song), !lyrics.isEmpty {
            remoteCandidates.append((.mediaLibrary, lyrics))
        }

        if let document = resolve(song: song, candidates: remoteCandidates) {
            cache(document, for: song.id)
            return document
        }

        AppLog.log("No usable lyrics found for \(song.title), source=\(song.source.rawValue)")
        cache(.empty, for: song.id)
        return .empty
    }

    private func cache(_ document: LyricsDocument, for songID: UUID) {
        memoryCache[songID] = document
        if document.lines.isEmpty {
            emptyCacheDates[songID] = Date()
        } else {
            emptyCacheDates.removeValue(forKey: songID)
        }
    }

    /// True when the user explicitly imported lyrics for this song.
    func hasImportedLyrics(for song: Song) -> Bool {
        FileManager.default.fileExists(atPath: boundLyricsURL(for: song).path)
    }

    func invalidate(songID: UUID? = nil) {
        if let songID {
            memoryCache.removeValue(forKey: songID)
            emptyCacheDates.removeValue(forKey: songID)
            wordTimedCache.removeValue(forKey: songID)
            wordTimedMisses.remove(songID)
        } else {
            memoryCache.removeAll()
            emptyCacheDates.removeAll()
            wordTimedCache.removeAll()
            wordTimedMisses.removeAll()
        }
    }

    /// Drops the negative ("no lyrics") results but keeps the positive ones.
    ///
    /// A negative result is only a snapshot of what was on disk when it was
    /// taken. The user can add a `.lrc` next to the audio file, or an iCloud file
    /// can finish downloading, while the app is backgrounded — without this the
    /// song kept reporting "无歌词" until the 300 s window happened to expire, and
    /// `lyrics(for:)` is only called again when the song changes.
    func invalidateNegativeResults() {
        for (songID, document) in memoryCache where document.lines.isEmpty {
            memoryCache.removeValue(forKey: songID)
        }
        emptyCacheDates.removeAll()
    }

    func attachExternalLyrics(_ source: String, to song: Song) throws {
        try AppDirectories.prepare()
        let destination = boundLyricsURL(for: song)
        try source.write(to: destination, atomically: true, encoding: .utf8)
        invalidate(songID: song.id)
    }

    private func resolve(
        song: Song,
        candidates: [(origin: LyricsOrigin, text: String)]
    ) -> LyricsDocument? {
        for candidate in candidates {
            let source = TextDecoding.repaired(candidate.text)
            let document = LyricsParser.parse(source, duration: song.duration)
            guard isUsableLyrics(document, for: song) else {
                let sample = source
                    .replacingOccurrences(of: "\n", with: " / ")
                    .prefix(140)
                AppLog.log(
                    "Rejected \(candidate.origin.label) lyrics for \(song.title): \(sample)"
                )
                continue
            }
            AppLog.log(
                "Lyrics loaded for \(song.title), origin=\(candidate.origin.label), sourceChars=\(source.count), lines=\(document.lines.count), translations=\(document.lines.filter { $0.translation != nil }.count), wordTimed=\(document.lines.filter(\.isWordTimed).count)"
            )
            return document
        }
        return nil
    }

    private func localCandidates(for song: Song) -> [(origin: LyricsOrigin, text: String)] {
        var candidates: [(origin: LyricsOrigin, text: String)] = []
        if let bound = boundLyrics(for: song), !bound.isEmpty {
            candidates.append((.imported, bound))
        }
        if let adjacent = adjacentLyrics(for: song), !adjacent.isEmpty {
            candidates.append((.adjacentFile, adjacent))
        }
        if let stored = song.embeddedLyrics, !stored.isEmpty {
            candidates.append((.storedMetadata, stored))
        }
        return candidates
    }

    private func boundLyricsURL(for song: Song) -> URL {
        AppDirectories.lyricsDirectory
            .appendingPathComponent("\(song.id.uuidString).lrc")
    }

    private func boundLyrics(for song: Song) -> String? {
        loadText(at: boundLyricsURL(for: song))
    }

    private func adjacentLyrics(for song: Song) -> String? {
        guard let audioURL = song.localURL else { return nil }
        let adjacent = audioURL.deletingPathExtension().appendingPathExtension("lrc")
        return loadText(at: adjacent)
    }

    private func loadText(at url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return TextDecoding.decode(data)
    }

    private func embeddedMetadataLyrics(for song: Song) async -> String? {
        let mediaURL: URL?
        if let id = song.mediaLibraryID,
           let item = MediaLibraryService.mediaItem(withPersistentID: id) {
            mediaURL = item.assetURL
        } else {
            mediaURL = nil
        }
        guard let url = song.localURL ?? mediaURL else { return nil }
        let asset = AVURLAsset(url: url)
        return await FileImportService.embeddedLyrics(for: asset)
    }

    private func mediaLibraryLyrics(for song: Song) -> String? {
        guard let id = song.mediaLibraryID,
              let item = MediaLibraryService.mediaItem(withPersistentID: id),
              let lyrics = item.lyrics?.trimmingCharacters(in: .whitespacesAndNewlines),
              !lyrics.isEmpty else {
            return nil
        }
        return TextDecoding.repaired(lyrics)
    }

    /// An instrumented LRC that came from the audio file itself, if there is one.
    ///
    /// Apple Music stores word-level timing as `[mm:ss.xx]<mm:ss.xx>word` lines in
    /// the lyrics field. Neither of the sources `lyrics(for:)` reads is guaranteed
    /// to carry that, and the plain `MPMediaItem.lyrics` iOS exposes is often the
    /// same text without the tags. Reading the file's own metadata first is what
    /// lets a karaoke-capable song actually animate word by word instead of falling
    /// back to an evenly spread guess.
    func wordTimedLyricsIfAvailable(for song: Song) async -> String? {
        if let cached = wordTimedCache[song.id] { return cached }
        if wordTimedMisses.contains(song.id) { return nil }

        if let imported = instrumentedText(from: localLyricsCandidates(for: song)) {
            wordTimedCache[song.id] = imported
            return imported
        }
        // A media-library asset's `assetURL` is an `ipod-library://` pseudo URL,
        // so only songs with a real file are worth opening.
        let url: URL? = song.localURL ?? MediaLibraryService
            .mediaItem(withPersistentID: song.mediaLibraryID ?? "")?
            .assetURL
        guard let url else {
            wordTimedMisses.insert(song.id)
            return nil
        }
        let asset = AVURLAsset(url: url)
        guard let embedded = await FileImportService.embeddedLyrics(for: asset),
              let timed = instrumentedText(from: [embedded]) else {
            wordTimedMisses.insert(song.id)
            return nil
        }
        wordTimedCache[song.id] = timed
        return timed
    }

    private func localLyricsCandidates(for song: Song) -> [String] {
        [boundLyrics(for: song), adjacentLyrics(for: song)]
            .compactMap { $0 }
    }

    private func instrumentedText(from candidates: [String]) -> String? {
        candidates.first { source in
            let repaired = TextDecoding.repaired(source)
            return repaired.contains("<") && Self.wordTimingRegex.firstMatch(
                in: repaired,
                range: NSRange(repaired.startIndex..<repaired.endIndex, in: repaired)
            ) != nil
        }
    }

    private static let wordTimingRegex = try! NSRegularExpression(
        pattern: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#
    )

    private func isUsableLyrics(_ document: LyricsDocument, for song: Song) -> Bool {
        let texts = document.lines
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !texts.isEmpty else { return false }

        let joined = texts.joined(separator: "\n")
        if TextDecoding.containsReplacementCharacter(joined) { return false }
        if TextDecoding.looksLikeMojibake(joined) { return false }

        if texts.count == 1 {
            return texts[0].localizedCaseInsensitiveCompare(song.title) != .orderedSame
        }

        let uniqueTexts = Set(texts.map { $0.lowercased() })
        if uniqueTexts.count == 1,
           let only = uniqueTexts.first,
           only.contains(song.title.lowercased()) {
            return false
        }

        let title = song.title.lowercased()
        let artist = song.artist.lowercased()
        let fakeLineCount = texts.filter { text in
            let normalized = text.lowercased()
            let combinesTitleAndArtist = normalized.contains(title)
                && !artist.isEmpty
                && normalized.contains(artist)
            return normalized == title
                || normalized == artist
                || combinesTitleAndArtist
        }.count
        return fakeLineCount < max(3, Int(Double(texts.count) * 0.8))
    }
}
