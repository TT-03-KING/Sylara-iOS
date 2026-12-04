import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct PortableTrack: Codable, Hashable {
    var title: String
    var artist: String
    var album: String
    var duration: Double
    /// The provider identity of an online song.
    ///
    /// Without these three, importing a backup on another device could only
    /// match songs that device already had: an online song is not a file, so
    /// there is nothing to find by title alone. With them, the row is recreated
    /// and stays playable.
    var externalID: String?
    var provider: String?
    var artworkURL: String?
    /// When the song entered the exporting device's collection. Optional so
    /// files exported before this field existed still decode.
    ///
    /// Carried across so that the "最近添加" sort — which reads this timestamp —
    /// orders an identical library the same way on two devices instead of
    /// showing each device's own import time. The file's own `modifiedAt` is
    /// not carried: it describes the source file on disk, and a fresh import
    /// keeps whatever its new copy says.
    var addedAt: Date?

    init(song: Song) {
        title = song.title
        artist = song.artist
        album = song.album
        duration = song.duration
        externalID = song.source == .online ? song.externalID : nil
        provider = song.source == .online ? (song.onlineProviderID ?? "netease") : nil
        artworkURL = song.source == .online ? song.onlineArtworkURL : nil
        addedAt = song.dateAdded
    }
}

struct PortablePlaylist: Codable, Hashable {
    var name: String
    var tracks: [PortableTrack]
    /// The song the user picked as the cover, if any. Optional so files
    /// exported before this field existed still decode.
    var coverTrack: PortableTrack? = nil
}

struct LibraryTransferEnvelope: Codable {
    var formatVersion: Int
    var exportedAt: Date
    var favorites: [PortableTrack]?
    var playlists: [PortablePlaylist]?
}

/// One signed-in account as it travels inside a settings file.
///
/// The cookie is a bearer credential, exactly like the single one this file used
/// to carry: whoever holds the file can act as the account until it expires.
/// The profile travels alongside it so an import can rebuild the list — and the
/// two roles — without needing the network to answer "who is this?" first.
struct PortableOnlineAccount: Codable, Equatable {
    var cookie: String
    var nickname: String
    var userID: Int64
    /// `none` / `vip` / `svip`, kept as text so an unknown future tier decodes
    /// into "unrecognised" rather than failing the whole file.
    var vipLevel: String
    var vipExpireTime: Date?
    /// Which role the account held on the exporting device. Import restores
    /// them, because "browse with this one, stream with that one" is part of
    /// what the user configured.
    var isContent: Bool
    var isPlayback: Bool
}

struct AppSettingsSnapshot: Codable, Equatable {
    var appearance: String
    var launchAnimationDuration: Double
    var showLaunchProgress: Bool
    var defaultPlaybackMode: String
    /// Optional so a settings file written before the setting existed still
    /// decodes; a missing value leaves the current finish alone.
    var miniPlayerMaterial: String?
    var lyricsFontSize: Double
    var lyricsFontWeight: Int
    var translationFontSize: Double
    var translationFontWeight: Int
    var showTranslation: Bool
    var artworkCornerRadius: Double
    var gridDensity: String
    var librarySort: String
    /// Optional so a settings file exported before these existed still decodes;
    /// a missing value leaves the current setting alone.
    var favoritesSort: String?
    var playlistSort: String?
    var playerBottomSpacing: Double?
    var miniPlayerHorizontalInset: Double?
    var playerTextColorHex: String?
    var playerTextWeight: Int?
    var playerHeaderYOffset: Double?
    /// Optional so an exported file from before the immersive cover existed
    /// still decodes; a missing value leaves the preference off.
    var playerImmersiveCover: Bool?
    var animatedArtworkEnabled: Bool?
    var lockScreenFullScreenEffect: Bool?
    var onlineSearchEnabled: Bool?
    var onlineAPIBaseURL: String?
    var syncFavoritesToOnlineLiked: Bool?
    /// The signed-in session cookie, so a restored backup is signed in too.
    ///
    /// This is a bearer credential: the exported file can act as the account
    /// until the cookie expires. It travels in the settings file because the
    /// user explicitly asked for account information to be included, and the
    /// export screen warns about it.
    var onlineSessionCookie: String?
    /// Every account the file carries. Absent in files written before the app
    /// supported more than one, which is why `onlineSessionCookie` is still
    /// decoded: it is the same field under its old shape.
    var onlineAccounts: [PortableOnlineAccount]?
    var pageBackgroundStyle: String?
    var pageBackgroundImageName: String?
    var pageBackgroundDim: Double?
    var pageBackgroundLift: Double?
    var pageBackgroundBlur: Double?

    init(
        appearance: String,
        launchAnimationDuration: Double,
        showLaunchProgress: Bool,
        defaultPlaybackMode: String,
        miniPlayerMaterial: String? = nil,
        lyricsFontSize: Double,
        lyricsFontWeight: Int,
        translationFontSize: Double,
        translationFontWeight: Int,
        showTranslation: Bool,
        artworkCornerRadius: Double,
        gridDensity: String,
        librarySort: String,
        favoritesSort: String? = nil,
        playlistSort: String? = nil,
        playerBottomSpacing: Double?,
        miniPlayerHorizontalInset: Double?,
        playerTextColorHex: String?,
        playerTextWeight: Int?,
        playerHeaderYOffset: Double?,
        playerImmersiveCover: Bool?,
        animatedArtworkEnabled: Bool?,
        lockScreenFullScreenEffect: Bool?,
        onlineSearchEnabled: Bool? = nil,
        onlineAPIBaseURL: String? = nil,
        syncFavoritesToOnlineLiked: Bool? = nil,
        onlineSessionCookie: String? = nil,
        onlineAccounts: [PortableOnlineAccount]? = nil,
        pageBackgroundStyle: String? = nil,
        pageBackgroundImageName: String? = nil,
        pageBackgroundDim: Double? = nil,
        pageBackgroundLift: Double? = nil,
        pageBackgroundBlur: Double? = nil
    ) {
        self.appearance = appearance
        self.launchAnimationDuration = launchAnimationDuration
        self.showLaunchProgress = showLaunchProgress
        self.defaultPlaybackMode = defaultPlaybackMode
        self.miniPlayerMaterial = miniPlayerMaterial
        self.lyricsFontSize = lyricsFontSize
        self.lyricsFontWeight = lyricsFontWeight
        self.translationFontSize = translationFontSize
        self.translationFontWeight = translationFontWeight
        self.showTranslation = showTranslation
        self.artworkCornerRadius = artworkCornerRadius
        self.gridDensity = gridDensity
        self.librarySort = librarySort
        self.favoritesSort = favoritesSort
        self.playlistSort = playlistSort
        self.playerBottomSpacing = playerBottomSpacing
        self.miniPlayerHorizontalInset = miniPlayerHorizontalInset
        self.playerTextColorHex = playerTextColorHex
        self.playerTextWeight = playerTextWeight
        self.playerHeaderYOffset = playerHeaderYOffset
        self.playerImmersiveCover = playerImmersiveCover
        self.animatedArtworkEnabled = animatedArtworkEnabled
        self.lockScreenFullScreenEffect = lockScreenFullScreenEffect
        self.onlineSearchEnabled = onlineSearchEnabled
        self.onlineAPIBaseURL = onlineAPIBaseURL
        self.syncFavoritesToOnlineLiked = syncFavoritesToOnlineLiked
        self.onlineSessionCookie = onlineSessionCookie
        self.onlineAccounts = onlineAccounts
        self.pageBackgroundStyle = pageBackgroundStyle
        self.pageBackgroundImageName = pageBackgroundImageName
        self.pageBackgroundDim = pageBackgroundDim
        self.pageBackgroundLift = pageBackgroundLift
        self.pageBackgroundBlur = pageBackgroundBlur
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try container.decode(String.self, forKey: .appearance)
        launchAnimationDuration = try container.decode(Double.self, forKey: .launchAnimationDuration)
        showLaunchProgress = try container.decode(Bool.self, forKey: .showLaunchProgress)
        defaultPlaybackMode = try container.decode(String.self, forKey: .defaultPlaybackMode)
        lyricsFontSize = try container.decode(Double.self, forKey: .lyricsFontSize)
        lyricsFontWeight = try container.decode(Int.self, forKey: .lyricsFontWeight)
        translationFontSize = try container.decode(Double.self, forKey: .translationFontSize)
        translationFontWeight = try container.decode(Int.self, forKey: .translationFontWeight)
        showTranslation = try container.decode(Bool.self, forKey: .showTranslation)
        artworkCornerRadius = try container.decode(Double.self, forKey: .artworkCornerRadius)
        gridDensity = try container.decode(String.self, forKey: .gridDensity)
        librarySort = try container.decode(String.self, forKey: .librarySort)
        favoritesSort = try container.decodeIfPresent(String.self, forKey: .favoritesSort)
        playlistSort = try container.decodeIfPresent(String.self, forKey: .playlistSort)
        playerBottomSpacing = try container.decodeIfPresent(Double.self, forKey: .playerBottomSpacing)
        miniPlayerHorizontalInset = try container.decodeIfPresent(Double.self, forKey: .miniPlayerHorizontalInset)
        playerTextColorHex = try container.decodeIfPresent(String.self, forKey: .playerTextColorHex)
        playerTextWeight = try container.decodeIfPresent(Int.self, forKey: .playerTextWeight)
        playerHeaderYOffset = try container.decodeIfPresent(Double.self, forKey: .playerHeaderYOffset)
        playerImmersiveCover = try container.decodeIfPresent(Bool.self, forKey: .playerImmersiveCover)
        animatedArtworkEnabled = try container.decodeIfPresent(Bool.self, forKey: .animatedArtworkEnabled)
        lockScreenFullScreenEffect = try container.decodeIfPresent(Bool.self, forKey: .lockScreenFullScreenEffect)
        onlineSearchEnabled = try container.decodeIfPresent(Bool.self, forKey: .onlineSearchEnabled)
        onlineAPIBaseURL = try container.decodeIfPresent(String.self, forKey: .onlineAPIBaseURL)
        syncFavoritesToOnlineLiked = try container.decodeIfPresent(Bool.self, forKey: .syncFavoritesToOnlineLiked)
        onlineSessionCookie = try container.decodeIfPresent(
            String.self,
            forKey: .onlineSessionCookie
        )
        // Lenient on purpose: a file whose account list is malformed should
        // still restore the *settings* it carries, rather than fail whole.
        onlineAccounts = (try? container.decodeIfPresent(
            [PortableOnlineAccount].self,
            forKey: .onlineAccounts
        )) ?? nil
        pageBackgroundStyle = try container.decodeIfPresent(
            String.self,
            forKey: .pageBackgroundStyle
        )
        pageBackgroundImageName = try container.decodeIfPresent(
            String.self,
            forKey: .pageBackgroundImageName
        )
        pageBackgroundDim = try container.decodeIfPresent(
            Double.self,
            forKey: .pageBackgroundDim
        )
        pageBackgroundLift = try container.decodeIfPresent(
            Double.self,
            forKey: .pageBackgroundLift
        )
        pageBackgroundBlur = try container.decodeIfPresent(
            Double.self,
            forKey: .pageBackgroundBlur
        )
    }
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
        // Checked before the full decode: a file written by a newer build should
        // say so, not fail with "格式不正确" halfway through a missing field.
        if let probe = try? JSONDecoder().decode(FormatVersionProbe.self, from: data),
           let version = probe.formatVersion,
           version > 1 {
            throw TransferError.unsupportedVersion(version)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}

/// Reads just the version stamp, so a newer file can be rejected politely.
private struct FormatVersionProbe: Decodable {
    var formatVersion: Int?
}

enum TransferError: LocalizedError {
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "这个文件由更新版本的 Sylara 导出（格式 v\(version)），当前版本无法读取。"
        }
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
