import AVFoundation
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
        let artworkData = metadata.artworkData.flatMap(compressArtwork)
        let sidecarLyrics = try? String(
            contentsOf: sourceURL.deletingPathExtension().appendingPathExtension("lrc"),
            encoding: .utf8
        )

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
            isUnavailable: false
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
        let lyricsIDs: Set<AVMetadataIdentifier> = [
            .commonIdentifierDescription,
            .id3MetadataUnsynchronizedLyric,
            .iTunesMetadataLyrics
        ]

        async let title = firstString(in: items, matching: titleIDs)
        async let artist = firstString(in: items, matching: artistIDs)
        async let album = firstString(in: items, matching: albumIDs)
        async let lyrics = firstString(in: items, matching: lyricsIDs)
        async let artworkData = firstData(
            in: items,
            matching: [.commonIdentifierArtwork, .iTunesMetadataCoverArt]
        )

        return await (title, artist, album, lyrics, artworkData)
    }

    private static func firstString(
        in items: [AVMetadataItem],
        matching identifiers: Set<AVMetadataIdentifier>
    ) async -> String? {
        for item in items {
            guard let identifier = item.identifier,
                  identifiers.contains(identifier) else {
                continue
            }
            if let value = try? await item.load(.stringValue), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func firstData(
        in items: [AVMetadataItem],
        matching identifiers: Set<AVMetadataIdentifier>
    ) async -> Data? {
        for item in items {
            guard let identifier = item.identifier,
                  identifiers.contains(identifier) else {
                continue
            }
            if let value = try? await item.load(.dataValue), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func compressArtwork(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return data }
        let maxSide: CGFloat = 900
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: 0.82)
    }
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
