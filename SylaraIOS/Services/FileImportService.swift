import AVFoundation
import CoreFoundation
import Foundation
import UIKit

struct ImportedSongCandidate {
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var localPath: String
    var artworkData: Data?
    var embeddedLyrics: String?
    var source: SongSource
    var mediaLibraryID: String?
    var isUnavailable: Bool
    var modifiedAt: Date?
}

enum FileImportService {
    static func importAudioFiles(_ urls: [URL]) async throws -> [ImportedSongCandidate] {
        try AppDirectories.prepare()
        var candidates: [ImportedSongCandidate] = []

        for url in urls {
            let candidate = try await importAudioFile(url)
            candidates.append(candidate)
        }
        return candidates
    }

    static func importLyricsFile(_ url: URL, into directory: URL? = nil) throws -> URL {
        try AppDirectories.prepare()
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let targetDirectory = directory ?? AppDirectories.lyricsDirectory
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let destination = targetDirectory.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }

    private static func importAudioFile(_ sourceURL: URL) async throws -> ImportedSongCandidate {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fileExtension = sourceURL.pathExtension.isEmpty ? "audio" : sourceURL.pathExtension
        let fileName = "\(UUID().uuidString).\(fileExtension)"
        let destinationURL = AppDirectories.musicDirectory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        var keepImportedFile = false
        defer {
            if !keepImportedFile {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        let asset = AVURLAsset(url: destinationURL)
        let items = try await metadataItems(for: asset)
        let metadata = await metadataValues(from: items)
        let assetDuration = try? await asset.load(.duration)
        let duration = assetDuration?.seconds ?? 0
        let fallbackTitle = sourceURL.deletingPathExtension().lastPathComponent
        let artworkData = metadata.artworkData.flatMap { compressArtwork($0, fileName: fileName) }
        let sidecarLyrics = sidecarLyrics(for: sourceURL)
        let modifiedAt = fileModificationDate(of: sourceURL)
            ?? fileModificationDate(of: destinationURL)

        let candidate = ImportedSongCandidate(
            title: metadata.title?.nonEmpty ?? fallbackTitle,
            artist: metadata.artist?.nonEmpty ?? "未知歌手",
            album: metadata.album?.nonEmpty ?? "未知专辑",
            duration: duration.isFinite ? max(0, duration) : 0,
            localPath: fileName,
            artworkData: artworkData,
            embeddedLyrics: metadata.lyrics ?? sidecarLyrics,
            source: .imported,
            mediaLibraryID: nil,
            isUnavailable: false,
            modifiedAt: modifiedAt
        )
        keepImportedFile = true
        return candidate
    }

    private static func metadataItems(for asset: AVAsset) async throws -> [AVMetadataItem] {
        var items = try await asset.load(.commonMetadata)
        let formats = try await asset.load(.availableMetadataFormats)
        for format in formats {
            items.append(contentsOf: try await asset.loadMetadata(for: format))
        }
        return items
    }

    private static func metadataValues(
        from items: [AVMetadataItem]
    ) async -> (title: String?, artist: String?, album: String?, lyrics: String?, artworkData: Data?) {
        let titleIDs: Set<AVMetadataIdentifier> = [
            .commonIdentifierTitle,
            .id3MetadataTitleDescription,
            .iTunesMetadataSongName
        ]
        let artistIDs: Set<AVMetadataIdentifier> = [
            .commonIdentifierArtist,
            .id3MetadataLeadPerformer,
            .iTunesMetadataArtist
        ]
        let albumIDs: Set<AVMetadataIdentifier> = [
            .commonIdentifierAlbumName,
            .id3MetadataAlbumTitle,
            .iTunesMetadataAlbum
        ]

        async let title = firstString(in: items, matching: titleIDs)
        async let artist = firstString(in: items, matching: artistIDs)
        async let album = firstString(in: items, matching: albumIDs)
        async let lyrics = embeddedLyrics(in: items)
        async let artworkData = artworkPayload(in: items)

        let titleValue = await title
        let artistValue = await artist
        let albumValue = await album
        let lyricsValue = await lyrics
        let artworkValue = await artworkData

        return (
            titleValue.map(TextDecoding.repaired),
            artistValue.map(TextDecoding.repaired),
            albumValue.map(TextDecoding.repaired),
            lyricsValue,
            artworkValue
        )
    }

    static func embeddedLyrics(for asset: AVAsset) async -> String? {
        guard let items = try? await metadataItems(for: asset) else { return nil }
        return await embeddedLyrics(in: items)
    }

    private static func embeddedLyrics(in items: [AVMetadataItem]) async -> String? {
        let knownIdentifiers: Set<AVMetadataIdentifier> = [
            .id3MetadataUnsynchronizedLyric,
            .iTunesMetadataLyrics
        ]
        let metadataKeywords = [
            "title", "artist", "album", "albumartist", "artwork",
            "cover", "genre", "date", "year", "track", "composer"
        ]
        var candidates: [String] = []

        for item in items {
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            let isKnownIdentifier = item.identifier.map {
                knownIdentifiers.contains($0)
            } ?? false
            let likelyLyrics = isKnownIdentifier
                || identifier.contains("lyric")
                || identifier.contains("uslt")
                || identifier.contains("sylt")
            if !likelyLyrics,
               metadataKeywords.contains(where: { identifier.contains($0) }) {
                continue
            }

            guard let value = await stringValue(for: item),
                  let lyrics = normalizedLyrics(value) else {
                continue
            }
            if likelyLyrics {
                return lyrics
            }
            if looksLikeLyrics(lyrics) {
                candidates.append(lyrics)
            }
        }
        return candidates.max(by: { $0.count < $1.count })
    }

    private static func normalizedLyrics(_ value: String) -> String? {
        let cleaned = value
            .replacingOccurrences(of: "\u{0000}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func stringValue(for item: AVMetadataItem) async -> String? {
        let stringValue = try? await item.load(.stringValue)
        let dataValue = try? await item.load(.dataValue)
        return TextDecoding.bestField(
            stringValue: stringValue,
            data: dataValue
        )?.text
    }

    private static func decodeTextData(_ data: Data) -> String? {
        TextDecoding.decode(data)
    }

    private static func looksLikeLyrics(_ value: String) -> Bool {
        if value.range(
            of: #"\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        let lines = value.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.count >= 3 && value.count >= 24
    }

    private static func sidecarLyrics(for sourceURL: URL) -> String? {
        let directory = sourceURL.deletingLastPathComponent()
        let accessed = directory.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                directory.stopAccessingSecurityScopedResource()
            }
        }

        let baseURL = sourceURL.deletingPathExtension()
        for fileExtension in ["lrc", "LRC"] {
            let url = baseURL.appendingPathExtension(fileExtension)
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let data = try? Data(contentsOf: url),
               let value = decodeTextData(data),
               let lyrics = normalizedLyrics(value) {
                return lyrics
            }
        }
        return nil
    }

    private static func firstString(
        in items: [AVMetadataItem],
        matching identifiers: Set<AVMetadataIdentifier>
    ) async -> String? {
        var best: String?
        var bestQuality = -Double.infinity

        for item in items {
            guard let identifier = item.identifier,
                  identifiers.contains(identifier) else {
                continue
            }
            let stringValue = try? await item.load(.stringValue)
            let dataValue = try? await item.load(.dataValue)
            guard let reading = TextDecoding.bestField(
                stringValue: stringValue,
                data: dataValue
            ) else {
                continue
            }
            if reading.quality > bestQuality + 0.02 {
                best = reading.text
                bestQuality = reading.quality
            }
        }
        return best
    }

    /// Raw tag payloads for the text fields, used to re-read tags that the
    /// system decoded with the wrong charset.
    static func refinedMetadata(
        for asset: AVAsset,
        current: (title: String, artist: String, album: String)
    ) async -> (title: String?, artist: String?, album: String?)? {
        guard let items = try? await metadataItems(for: asset), !items.isEmpty else {
            return nil
        }
        let title = await refinedValue(
            in: items,
            matching: [
                .commonIdentifierTitle,
                .id3MetadataTitleDescription,
                .iTunesMetadataSongName
            ],
            current: current.title
        )
        let artist = await refinedValue(
            in: items,
            matching: [
                .commonIdentifierArtist,
                .id3MetadataLeadPerformer,
                .iTunesMetadataArtist
            ],
            current: current.artist
        )
        let album = await refinedValue(
            in: items,
            matching: [
                .commonIdentifierAlbumName,
                .id3MetadataAlbumTitle,
                .iTunesMetadataAlbum
            ],
            current: current.album
        )
        guard title != nil || artist != nil || album != nil else { return nil }
        return (title, artist, album)
    }

    private static func refinedValue(
        in items: [AVMetadataItem],
        matching identifiers: Set<AVMetadataIdentifier>,
        current: String
    ) async -> String? {
        for item in items {
            guard let identifier = item.identifier,
                  identifiers.contains(identifier),
                  let data = try? await item.load(.dataValue),
                  !data.isEmpty else {
                continue
            }
            guard let value = TextDecoding.refined(data, current: current),
                  value != current else {
                continue
            }
            return value
        }
        return nil
    }

    /// Cover art, read across every metadata format.
    ///
    /// MP3 files carry the artwork in the ID3 APIC frame, whose identifier is
    /// `AVMetadataID3MetadataAttachedPicture` (`id3/APIC`); FLAC keeps it in a
    /// `METADATA_BLOCK_PICTURE` comment. AVFoundation does not always map those
    /// onto `commonIdentifierArtwork`, so a fixed identifier list silently
    /// dropped the frame and imported songs ended up without a cover. The
    /// identifier is now matched by keyword as well, and each payload has to
    /// decode as an image before it is accepted.
    static func artworkPayload(in items: [AVMetadataItem]) async -> Data? {
        let exactIdentifiers: Set<AVMetadataIdentifier> = [
            .commonIdentifierArtwork,
            .iTunesMetadataCoverArt,
            .id3MetadataAttachedPicture,
            .quickTimeMetadataCoverArt,
            .isoMetadataCoverArt
        ]
        let keywords = [
            "apic", "covr", "coverart", "cover", "artwork", "picture", "image", "thumbnail"
        ]

        var fallback: Data?
        for item in items {
            guard let identifier = item.identifier else { continue }
            let raw = identifier.rawValue.lowercased()
            let isExact = exactIdentifiers.contains(identifier)
            let isKeywordMatch = keywords.contains { raw.contains($0) }
            guard isExact || isKeywordMatch else { continue }
            guard let value = try? await item.load(.dataValue), !value.isEmpty else { continue }
            guard UIImage(data: value) != nil else { continue }

            if isExact {
                return value
            }
            if fallback == nil {
                fallback = value
            }
        }
        return fallback
    }

    static func compressArtworkForBackfill(_ data: Data) -> Data? {
        compressArtwork(data, fileName: "backfill")
    }

    private static func compressArtwork(_ data: Data, fileName: String) -> Data? {
        guard let image = UIImage(data: data) else {
            AppLog.log("Artwork decode failed for \(fileName), bytes=\(data.count)")
            return nil
        }
        guard image.size.width > 0, image.size.height > 0 else {
            AppLog.log("Artwork has no size for \(fileName)")
            return nil
        }
        let maxSide: CGFloat = 900
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let compressed = resized.jpegData(compressionQuality: 0.82) else {
            AppLog.log("Artwork compression failed for \(fileName)")
            return nil
        }
        return compressed
    }

    private static func fileModificationDate(of url: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[.modificationDate] as? Date
    }

}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
