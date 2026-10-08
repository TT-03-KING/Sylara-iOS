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

        let source: String?
        if let embedded = song.embeddedLyrics, !embedded.isEmpty {
            source = embedded
        } else if let sidecar = try? sidecarLyrics(for: song) {
            source = sidecar
        } else if let mediaLyrics = mediaLibraryLyrics(for: song) {
            source = mediaLyrics
        } else if let embedded = await embeddedMetadataLyrics(for: song) {
            song.embeddedLyrics = embedded
            source = embedded
        } else {
            source = nil
        }

        let document: LyricsDocument
        if let source, !source.isEmpty {
            document = LyricsParser.parse(source, duration: song.duration)
            AppLog.log(
                "Lyrics loaded for \(song.title), sourceChars=\(source.count), lines=\(document.lines.count)"
            )
        } else {
            document = .empty
            AppLog.log("No lyrics found for \(song.title), source=\(song.source.rawValue)")
        }

        memoryCache[song.id] = document
        return document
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

}
