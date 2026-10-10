import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct PortableTrack: Codable, Hashable {
    var title: String
    var artist: String
    var album: String
    var duration: Double

    init(song: Song) {
        title = song.title
        artist = song.artist
        album = song.album
        duration = song.duration
    }
}

struct PortablePlaylist: Codable, Hashable {
    var name: String
    var tracks: [PortableTrack]
}

struct LibraryTransferEnvelope: Codable {
    var formatVersion: Int
    var exportedAt: Date
    var favorites: [PortableTrack]?
    var playlists: [PortablePlaylist]?
}

struct AppSettingsSnapshot: Codable, Equatable {
    var appearance: String
    var accentColor: String
    var customAccentHex: String?
    var launchAnimationDuration: Double
    var showLaunchProgress: Bool
    var defaultPlaybackMode: String
    var lyricsFontSize: Double
    var lyricsFontWeight: Int
    var translationFontSize: Double
    var translationFontWeight: Int
    var showTranslation: Bool
    var resumePlayback: Bool
    var artworkCornerRadius: Double
    var gridDensity: String
    var librarySort: String
    var playerControlSize: Double?
    var playerActionSpacing: Double?
    var playerBottomSpacing: Double?
    var miniPlayerHorizontalInset: Double?
    var playerTextColorHex: String?
    var playerTextWeight: Int?
    var playerHeaderYOffset: Double?
    var lyricsTopPadding: Double?
    var lyricsBottomPadding: Double?
}

struct SettingsTransferEnvelope: Codable {
    var formatVersion: Int
    var exportedAt: Date
    var settings: AppSettingsSnapshot
}

enum TransferService {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}

struct TransferDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
