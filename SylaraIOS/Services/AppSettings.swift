import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class AppSettings {
    var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: Keys.appearance) }
    }
    var launchAnimationDuration: Double {
        didSet { defaults.set(launchAnimationDuration, forKey: Keys.launchAnimationDuration) }
    }
    var showLaunchProgress: Bool {
        didSet { defaults.set(showLaunchProgress, forKey: Keys.showLaunchProgress) }
    }
    var defaultPlaybackMode: PlaybackMode {
        didSet { defaults.set(defaultPlaybackMode.rawValue, forKey: Keys.defaultPlaybackMode) }
    }
    var lyricsFontSize: Double {
        didSet { defaults.set(lyricsFontSize, forKey: Keys.lyricsFontSize) }
    }
    var lyricsFontWeight: Int {
        didSet { defaults.set(lyricsFontWeight, forKey: Keys.lyricsFontWeight) }
    }
    var translationFontSize: Double {
        didSet { defaults.set(translationFontSize, forKey: Keys.translationFontSize) }
    }
    var translationFontWeight: Int {
        didSet { defaults.set(translationFontWeight, forKey: Keys.translationFontWeight) }
    }
    var showTranslation: Bool {
        didSet { defaults.set(showTranslation, forKey: Keys.showTranslation) }
    }
    var artworkCornerRadius: Double {
        didSet { defaults.set(artworkCornerRadius, forKey: Keys.artworkCornerRadius) }
    }
    var gridDensity: GridDensity {
        didSet { defaults.set(gridDensity.rawValue, forKey: Keys.gridDensity) }
    }
    var librarySort: LibrarySort {
        didSet { defaults.set(librarySort.rawValue, forKey: Keys.librarySort) }
    }
    var playerControlSize: Double {
        didSet { defaults.set(playerControlSize, forKey: Keys.playerControlSize) }
    }
    var playerActionSpacing: Double {
        didSet { defaults.set(playerActionSpacing, forKey: Keys.playerActionSpacing) }
    }
    var playerBottomSpacing: Double {
        didSet { defaults.set(playerBottomSpacing, forKey: Keys.playerBottomSpacing) }
    }
    var miniPlayerHorizontalInset: Double {
        didSet { defaults.set(miniPlayerHorizontalInset, forKey: Keys.miniPlayerHorizontalInset) }
    }
    var playerTextColorHex: String {
        didSet { defaults.set(playerTextColorHex, forKey: Keys.playerTextColorHex) }
    }
    var playerTextWeight: Int {
        didSet { defaults.set(playerTextWeight, forKey: Keys.playerTextWeight) }
    }
    var playerHeaderYOffset: Double {
        didSet { defaults.set(playerHeaderYOffset, forKey: Keys.playerHeaderYOffset) }
    }
    var lyricsTopPadding: Double {
        didSet { defaults.set(lyricsTopPadding, forKey: Keys.lyricsTopPadding) }
    }
    var lyricsBottomPadding: Double {
        didSet { defaults.set(lyricsBottomPadding, forKey: Keys.lyricsBottomPadding) }
    }
    var animatedArtworkEnabled: Bool {
        didSet { defaults.set(animatedArtworkEnabled, forKey: Keys.animatedArtworkEnabled) }
    }

    var tintColor: Color {
        Color(red: 0.92, green: 0.18, blue: 0.28)
    }

    var playerTextColor: Color {
        Self.color(fromHex: playerTextColorHex) ?? .white
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = AppAppearance(rawValue: defaults.string(forKey: Keys.appearance) ?? "") ?? .system
        launchAnimationDuration = defaults.object(forKey: Keys.launchAnimationDuration) as? Double ?? 0.7
        showLaunchProgress = defaults.object(forKey: Keys.showLaunchProgress) as? Bool ?? false
        defaultPlaybackMode = PlaybackMode(rawValue: defaults.string(forKey: Keys.defaultPlaybackMode) ?? "") ?? .stableRandom
        lyricsFontSize = defaults.object(forKey: Keys.lyricsFontSize) as? Double ?? 22
        lyricsFontWeight = defaults.object(forKey: Keys.lyricsFontWeight) as? Int ?? 800
        translationFontSize = defaults.object(forKey: Keys.translationFontSize) as? Double ?? 16
        translationFontWeight = defaults.object(forKey: Keys.translationFontWeight) as? Int ?? 600
        showTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        artworkCornerRadius = defaults.object(forKey: Keys.artworkCornerRadius) as? Double ?? 10
        gridDensity = GridDensity(rawValue: defaults.string(forKey: Keys.gridDensity) ?? "") ?? .compact
        librarySort = Self.storedLibrarySort(defaults.string(forKey: Keys.librarySort))
        playerControlSize = defaults.object(forKey: Keys.playerControlSize) as? Double ?? 75
        playerActionSpacing = defaults.object(forKey: Keys.playerActionSpacing) as? Double ?? 28
        playerBottomSpacing = defaults.object(forKey: Keys.playerBottomSpacing) as? Double ?? 26
        miniPlayerHorizontalInset = defaults.object(forKey: Keys.miniPlayerHorizontalInset) as? Double ?? 14
        playerTextColorHex = defaults.string(forKey: Keys.playerTextColorHex) ?? "#FFFFFF"
        playerTextWeight = defaults.object(forKey: Keys.playerTextWeight) as? Int ?? 800
        playerHeaderYOffset = defaults.object(forKey: Keys.playerHeaderYOffset) as? Double ?? 33
        lyricsTopPadding = defaults.object(forKey: Keys.lyricsTopPadding) as? Double ?? 70
        lyricsBottomPadding = defaults.object(forKey: Keys.lyricsBottomPadding) as? Double ?? 64
        animatedArtworkEnabled = defaults.object(forKey: Keys.animatedArtworkEnabled) as? Bool ?? true
    }

    func snapshot() -> AppSettingsSnapshot {
        AppSettingsSnapshot(
            appearance: appearance.rawValue,
            launchAnimationDuration: launchAnimationDuration,
            showLaunchProgress: showLaunchProgress,
            defaultPlaybackMode: defaultPlaybackMode.rawValue,
            lyricsFontSize: lyricsFontSize,
            lyricsFontWeight: lyricsFontWeight,
            translationFontSize: translationFontSize,
            translationFontWeight: translationFontWeight,
            showTranslation: showTranslation,
            artworkCornerRadius: artworkCornerRadius,
            gridDensity: gridDensity.rawValue,
            librarySort: librarySort.rawValue,
            playerControlSize: playerControlSize,
            playerActionSpacing: playerActionSpacing,
            playerBottomSpacing: playerBottomSpacing,
            miniPlayerHorizontalInset: miniPlayerHorizontalInset,
            playerTextColorHex: playerTextColorHex,
            playerTextWeight: playerTextWeight,
            playerHeaderYOffset: playerHeaderYOffset,
            lyricsTopPadding: lyricsTopPadding,
            lyricsBottomPadding: lyricsBottomPadding,
            animatedArtworkEnabled: animatedArtworkEnabled
        )
    }

    func apply(_ snapshot: AppSettingsSnapshot) {
        appearance = AppAppearance(rawValue: snapshot.appearance) ?? appearance
        launchAnimationDuration = min(4, max(0.5, snapshot.launchAnimationDuration))
        showLaunchProgress = snapshot.showLaunchProgress
        defaultPlaybackMode = PlaybackMode(rawValue: snapshot.defaultPlaybackMode) ?? defaultPlaybackMode
        lyricsFontSize = min(48, max(18, snapshot.lyricsFontSize))
        lyricsFontWeight = min(1000, max(300, snapshot.lyricsFontWeight))
        translationFontSize = min(30, max(12, snapshot.translationFontSize))
        translationFontWeight = min(1000, max(300, snapshot.translationFontWeight))
        showTranslation = snapshot.showTranslation
        artworkCornerRadius = min(28, max(0, snapshot.artworkCornerRadius))
        gridDensity = GridDensity(rawValue: snapshot.gridDensity) ?? gridDensity
        librarySort = LibrarySort(rawValue: snapshot.librarySort) ?? librarySort
        playerControlSize = min(76, max(52, snapshot.playerControlSize ?? playerControlSize))
        playerActionSpacing = min(40, max(14, snapshot.playerActionSpacing ?? playerActionSpacing))
        playerBottomSpacing = min(44, max(12, snapshot.playerBottomSpacing ?? playerBottomSpacing))
        miniPlayerHorizontalInset = min(24, max(0, snapshot.miniPlayerHorizontalInset ?? miniPlayerHorizontalInset))
        playerTextColorHex = snapshot.playerTextColorHex ?? playerTextColorHex
        playerTextWeight = min(900, max(300, snapshot.playerTextWeight ?? playerTextWeight))
        playerHeaderYOffset = min(80, max(0, snapshot.playerHeaderYOffset ?? playerHeaderYOffset))
        lyricsTopPadding = min(180, max(0, snapshot.lyricsTopPadding ?? lyricsTopPadding))
        lyricsBottomPadding = min(180, max(0, snapshot.lyricsBottomPadding ?? lyricsBottomPadding))
        animatedArtworkEnabled = snapshot.animatedArtworkEnabled ?? animatedArtworkEnabled
    }

    func setPlayerTextColor(_ color: Color) {
        playerTextColorHex = Self.hexString(from: color)
    }

    /// Older builds offered "duration" and "recently modified" sorts, which no
    /// longer exist. Unknown values fall back to the default rather than losing
    /// the preference entirely.
    private static func storedLibrarySort(_ raw: String?) -> LibrarySort {
        guard let raw, !raw.isEmpty, let sort = LibrarySort(rawValue: raw) else {
            return .recent
        }
        return sort
    }

    private static func color(fromHex hex: String) -> Color? {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") {
            value.removeFirst()
        }
        guard value.count == 6, let number = UInt64(value, radix: 16) else {
            return nil
        }
        return Color(
            red: Double((number >> 16) & 0xFF) / 255,
            green: Double((number >> 8) & 0xFF) / 255,
            blue: Double(number & 0xFF) / 255
        )
    }

    private static func hexString(from color: Color) -> String {
        let uiColor = UIColor(color)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(
            format: "#%02X%02X%02X",
            Int(round(red * 255)),
            Int(round(green * 255)),
            Int(round(blue * 255))
        )
    }
}

enum AppAppearance: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum GridDensity: String, Codable, CaseIterable, Identifiable {
    case compact
    case comfortable
    case large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: return "紧凑"
        case .comfortable: return "标准"
        case .large: return "大封面"
        }
    }

    func columns(for width: CGFloat) -> Int {
        switch self {
        case .compact:
            return width > 700 ? 6 : 3
        case .comfortable:
            return width > 700 ? 4 : 2
        case .large:
            return width > 700 ? 3 : 2
        }
    }

    /// Minimum cell width for an adaptive grid. Shared by every browser screen
    /// so the same density setting looks identical everywhere.
    var minimumCellWidth: CGFloat {
        switch self {
        case .compact: return 96
        case .comfortable: return 150
        case .large: return 185
        }
    }

    var spacing: CGFloat {
        self == .compact ? 11 : 15
    }
}

enum LibrarySort: String, Codable, CaseIterable, Identifiable {
    case recent
    case title
    case artist
    case album
    case playCount

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recent: return "最近添加"
        case .title: return "歌曲名称"
        case .artist: return "歌手"
        case .album: return "专辑"
        case .playCount: return "播放次数"
        }
    }

    /// Icons are shared by the sort menu and the Settings picker so both entry
    /// points read the same way.
    var icon: String {
        switch self {
        case .recent: return "clock"
        case .title: return "textformat"
        case .artist: return "music.mic"
        case .album: return "square.stack"
        case .playCount: return "play.circle"
        }
    }
}

private enum Keys {
    static let appearance = "sylara.ios.appearance"
    static let launchAnimationDuration = "sylara.ios.launchAnimationDuration"
    static let showLaunchProgress = "sylara.ios.showLaunchProgress"
    static let defaultPlaybackMode = "sylara.ios.defaultPlaybackMode"
    static let lyricsFontSize = "sylara.ios.lyricsFontSize"
    static let lyricsFontWeight = "sylara.ios.lyricsFontWeight"
    static let translationFontSize = "sylara.ios.translationFontSize"
    static let translationFontWeight = "sylara.ios.translationFontWeight"
    static let showTranslation = "sylara.ios.showTranslation"
    static let artworkCornerRadius = "sylara.ios.artworkCornerRadius"
    static let gridDensity = "sylara.ios.gridDensity"
    static let librarySort = "sylara.ios.librarySort"
    static let playerControlSize = "sylara.ios.playerControlSize"
    static let playerActionSpacing = "sylara.ios.playerActionSpacing"
    static let playerBottomSpacing = "sylara.ios.playerBottomSpacing"
    static let miniPlayerHorizontalInset = "sylara.ios.miniPlayerHorizontalInset"
    static let playerTextColorHex = "sylara.ios.playerTextColorHex"
    static let playerTextWeight = "sylara.ios.playerTextWeight"
    static let playerHeaderYOffset = "sylara.ios.playerHeaderYOffset"
    static let lyricsTopPadding = "sylara.ios.lyricsTopPadding"
    static let lyricsBottomPadding = "sylara.ios.lyricsBottomPadding"
    static let animatedArtworkEnabled = "sylara.ios.animatedArtworkEnabled"
}
