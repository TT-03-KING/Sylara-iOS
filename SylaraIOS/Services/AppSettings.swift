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
    /// Sort for the 喜爱 tab. `.followLibrary` keeps the previous behaviour where
    /// the tab mirrored the library's order, so an existing user sees no change
    /// until they deliberately pick something else.
    var favoritesSort: FavoritesSort {
        didSet { defaults.set(favoritesSort.rawValue, forKey: Keys.favoritesSort) }
    }
    /// Sort for a playlist's songs. `.manual` is the order the user added them in,
    /// which is what the playlist used to always be.
    var playlistSort: PlaylistSort {
        didSet { defaults.set(playlistSort.rawValue, forKey: Keys.playlistSort) }
    }
    /// Vertical rhythm of the player's bottom chrome. Still read by the player,
    /// but no longer exposed as a slider: the default suits every device and the
    /// control was noise.
    var playerBottomSpacing: Double {
        didSet { defaults.set(playerBottomSpacing, forKey: Keys.playerBottomSpacing) }
    }
    /// Horizontal inset of the mini player. Kept for imported settings from
    /// older versions; the player uses the default when unset.
    var miniPlayerHorizontalInset: Double {
        didSet { defaults.set(miniPlayerHorizontalInset, forKey: Keys.miniPlayerHorizontalInset) }
    }
    var playerTextColorHex: String {
        didSet { defaults.set(playerTextColorHex, forKey: Keys.playerTextColorHex) }
    }
    var playerTextWeight: Int {
        didSet { defaults.set(playerTextWeight, forKey: Keys.playerTextWeight) }
    }
    /// Legacy value from the old "player layout" sliders. It is still imported and
    /// exported so an older settings file round-trips, but the player no longer
    /// applies it: a stale offset (33pt in the field) pushed the floating dismiss
    /// control down onto the cover.
    var playerHeaderYOffset: Double {
        didSet { defaults.set(playerHeaderYOffset, forKey: Keys.playerHeaderYOffset) }
    }
    var animatedArtworkEnabled: Bool {
        didSet { defaults.set(animatedArtworkEnabled, forKey: Keys.animatedArtworkEnabled) }
    }
    /// Full-screen lock screen effect from the cover. Only available on iOS 26
    /// and later; the setting is hidden on older systems.
    var lockScreenFullScreenEffect: Bool {
        didSet { defaults.set(lockScreenFullScreenEffect, forKey: Keys.lockScreenFullScreenEffect) }
    }

    /// True when the device can render the full-screen lock screen effect.
    var supportsLockScreenFullScreenEffect: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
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
        favoritesSort = FavoritesSort(rawValue: defaults.string(forKey: Keys.favoritesSort) ?? "")
            ?? .followLibrary
        playlistSort = PlaylistSort(rawValue: defaults.string(forKey: Keys.playlistSort) ?? "")
            ?? .manual
        playerBottomSpacing = defaults.object(forKey: Keys.playerBottomSpacing) as? Double ?? 26
        miniPlayerHorizontalInset = defaults.object(forKey: Keys.miniPlayerHorizontalInset) as? Double ?? 14
        playerTextColorHex = defaults.string(forKey: Keys.playerTextColorHex) ?? "#FFFFFF"
        playerTextWeight = defaults.object(forKey: Keys.playerTextWeight) as? Int ?? 800
        playerHeaderYOffset = defaults.object(forKey: Keys.playerHeaderYOffset) as? Double ?? 0
        animatedArtworkEnabled = defaults.object(forKey: Keys.animatedArtworkEnabled) as? Bool ?? true
        lockScreenFullScreenEffect = defaults.object(forKey: Keys.lockScreenFullScreenEffect) as? Bool ?? true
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
            favoritesSort: favoritesSort.rawValue,
            playlistSort: playlistSort.rawValue,
            playerBottomSpacing: playerBottomSpacing,
            miniPlayerHorizontalInset: miniPlayerHorizontalInset,
            playerTextColorHex: playerTextColorHex,
            playerTextWeight: playerTextWeight,
            playerHeaderYOffset: playerHeaderYOffset,
            animatedArtworkEnabled: animatedArtworkEnabled,
            lockScreenFullScreenEffect: lockScreenFullScreenEffect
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
        favoritesSort = snapshot.favoritesSort
            .flatMap(FavoritesSort.init(rawValue:)) ?? favoritesSort
        playlistSort = snapshot.playlistSort
            .flatMap(PlaylistSort.init(rawValue:)) ?? playlistSort
        playerBottomSpacing = min(44, max(12, snapshot.playerBottomSpacing ?? playerBottomSpacing))
        miniPlayerHorizontalInset = min(24, max(0, snapshot.miniPlayerHorizontalInset ?? miniPlayerHorizontalInset))
        playerTextColorHex = snapshot.playerTextColorHex ?? playerTextColorHex
        playerTextWeight = min(900, max(300, snapshot.playerTextWeight ?? playerTextWeight))
        playerHeaderYOffset = min(80, max(0, snapshot.playerHeaderYOffset ?? playerHeaderYOffset))
        animatedArtworkEnabled = snapshot.animatedArtworkEnabled ?? animatedArtworkEnabled
        lockScreenFullScreenEffect = snapshot.lockScreenFullScreenEffect ?? lockScreenFullScreenEffect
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

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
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

/// Sort for the 喜爱 tab.
///
/// It exists separately from `LibrarySort` so the tab can be given its own order.
/// `.followLibrary` is the default and reproduces the old behaviour, where the
/// tab had no order of its own and simply mirrored the library setting.
enum FavoritesSort: String, Codable, CaseIterable, Identifiable {
    case followLibrary
    case recent
    case title
    case artist
    case album
    case playCount

    var id: String { rawValue }

    var title: String {
        switch self {
        case .followLibrary: return "跟随资料库"
        case .recent: return "最近添加"
        case .title: return "歌曲名称"
        case .artist: return "歌手"
        case .album: return "专辑"
        case .playCount: return "播放次数"
        }
    }

    var icon: String {
        switch self {
        case .followLibrary: return "arrow.triangle.2.circlepath"
        case .recent: return LibrarySort.recent.icon
        case .title: return LibrarySort.title.icon
        case .artist: return LibrarySort.artist.icon
        case .album: return LibrarySort.album.icon
        case .playCount: return LibrarySort.playCount.icon
        }
    }

    /// The library sort this maps to. `.followLibrary` resolves to `.recent`,
    /// which is only a placeholder — callers check for `.followLibrary` and use
    /// the library's own setting instead.
    ///
    /// Every case is spelled `LibrarySort.<case>` because `FavoritesSort` defines
    /// cases with the same names.
    var resolved: LibrarySort {
        switch self {
        case .followLibrary: return LibrarySort.recent
        case .recent: return LibrarySort.recent
        case .title: return LibrarySort.title
        case .artist: return LibrarySort.artist
        case .album: return LibrarySort.album
        case .playCount: return LibrarySort.playCount
        }
    }
}

/// Sort for the songs inside a playlist.
///
/// `.manual` is the playlist's own stored order (`PlaylistItem.position`), which
/// is what a playlist has always been. It leads the list because it is the
/// meaningful default: a playlist is a sequence the user assembled by hand.
enum PlaylistSort: String, Codable, CaseIterable, Identifiable {
    case manual
    case recent
    case title
    case artist
    case album
    case playCount

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return "添加顺序"
        case .recent: return "最近添加"
        case .title: return "歌曲名称"
        case .artist: return "歌手"
        case .album: return "专辑"
        case .playCount: return "播放次数"
        }
    }

    var icon: String {
        switch self {
        case .manual: return "list.number"
        // `resolved` is optional because `.manual` has no library sort behind it,
        // and that case is already handled above.
        case .recent: return LibrarySort.recent.icon
        case .title: return LibrarySort.title.icon
        case .artist: return LibrarySort.artist.icon
        case .album: return LibrarySort.album.icon
        case .playCount: return LibrarySort.playCount.icon
        }
    }

    /// `nil` for `.manual`, meaning "keep the playlist's own order".
    ///
    /// Every case is spelled `LibrarySort.<case>` on purpose: `PlaylistSort` has
    /// cases with the same names, and a bare `.recent` here would be resolved
    /// against the enum being defined rather than the one being returned.
    var resolved: LibrarySort? {
        switch self {
        case .manual: return nil
        case .recent: return LibrarySort.recent
        case .title: return LibrarySort.title
        case .artist: return LibrarySort.artist
        case .album: return LibrarySort.album
        case .playCount: return LibrarySort.playCount
        }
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
    static let favoritesSort = "sylara.ios.favoritesSort"
    static let playlistSort = "sylara.ios.playlistSort"
    static let playerBottomSpacing = "sylara.ios.playerBottomSpacing"
    static let miniPlayerHorizontalInset = "sylara.ios.miniPlayerHorizontalInset"
    static let playerTextColorHex = "sylara.ios.playerTextColorHex"
    static let playerTextWeight = "sylara.ios.playerTextWeight"
    static let playerHeaderYOffset = "sylara.ios.playerHeaderYOffset"
    static let animatedArtworkEnabled = "sylara.ios.animatedArtworkEnabled"
    static let lockScreenFullScreenEffect = "sylara.ios.lockScreenFullScreenEffect"
}
