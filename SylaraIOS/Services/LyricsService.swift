import Foundation
import Observation
import AVFoundation

@MainActor
@Observable
final class LyricsService {
    @ObservationIgnored private var memoryCache: [UUID: LyricsDocument] = [:]

    func lyrics(for song: Song) async -> LyricsDocument {
        if let cached = memoryCache[song.id] {
            return cached
        }

        var candidates: [String] = []
        if let embedded = song.embeddedLyrics, !embedded.isEmpty {
            candidates.append(embedded)
        }
        if let sidecar = try? sidecarLyrics(for: song), !sidecar.isEmpty {
            candidates.append(sidecar)
        }
        if let embedded = await embeddedMetadataLyrics(for: song), !embedded.isEmpty {
            song.embeddedLyrics = embedded
            candidates.append(embedded)
        }
        if let mediaLyrics = mediaLibraryLyrics(for: song), !mediaLyrics.isEmpty {
            candidates.append(mediaLyrics)
        }

        for source in candidates {
            let document = LyricsParser.parse(source, duration: song.duration)
            guard isUsableLyrics(document, for: song) else {
                let sample = source
                    .replacingOccurrences(of: "\n", with: " / ")
                    .prefix(140)
                AppLog.log("Rejected repeated lyric metadata for \(song.title): \(sample)")
                continue
            }
            AppLog.log(
                "Lyrics loaded for \(song.title), sourceChars=\(source.count), lines=\(document.lines.count), translations=\(document.lines.filter { $0.translation != nil }.count), wordTimed=\(document.lines.filter(\.isWordTimed).count)"
            )
            memoryCache[song.id] = document
            return document
        }

        AppLog.log("No usable lyrics found for \(song.title), source=\(song.source.rawValue)")
        memoryCache[song.id] = .empty
        return .empty
    }

    func invalidate(songID: UUID? = nil) {
        if let songID {
            memoryCache.removeValue(forKey: songID)
        } else {
            memoryCache.removeAll()
        }
    }

    func attachExternalLyrics(_ source: String, to song: Song) throws {
        try AppDirectories.prepare()
        let destination = AppDirectories.lyricsDirectory
            .appendingPathComponent("\(song.id.uuidString).lrc")
        try source.write(to: destination, atomically: true, encoding: .utf8)
        invalidate(songID: song.id)
    }

    private func sidecarLyrics(for song: Song) throws -> String? {
        let lyricIDURL = AppDirectories.lyricsDirectory
            .appendingPathComponent("\(song.id.uuidString).lrc")
        if FileManager.default.fileExists(atPath: lyricIDURL.path) {
            return try String(contentsOf: lyricIDURL, encoding: .utf8)
        }

        guard let audioURL = song.localURL else { return nil }
        let adjacent = audioURL.deletingPathExtension().appendingPathExtension("lrc")
        guard FileManager.default.fileExists(atPath: adjacent.path) else { return nil }
        return try String(contentsOf: adjacent, encoding: .utf8)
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
        return lyrics
    }

    private func isUsableLyrics(_ document: LyricsDocument, for song: Song) -> Bool {
        let texts = document.lines
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !texts.isEmpty else { return false }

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
