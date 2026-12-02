import Foundation

/// Every `UserDefaults` key the app stores settings under.
///
/// The keys used to be spread over a private `Keys` enum in each file that
/// happened to write them, and one of them was written out as a literal string in
/// a different file from the enum that declared it — a rename in one place then
/// silently stopped the setting from being read in the other. A single list makes
/// that class of bug impossible to introduce again.
enum SettingKey: String {
    // Appearance and layout
    case appearance = "sylara.ios.appearance"
    case launchAnimationDuration = "sylara.ios.launchAnimationDuration"
    case showLaunchProgress = "sylara.ios.showLaunchProgress"
    case artworkCornerRadius = "sylara.ios.artworkCornerRadius"
    case gridDensity = "sylara.ios.gridDensity"
    case playerTextColorHex = "sylara.ios.playerTextColorHex"
    case playerTextWeight = "sylara.ios.playerTextWeight"
    case playerBottomSpacing = "sylara.ios.playerBottomSpacing"
    case miniPlayerHorizontalInset = "sylara.ios.miniPlayerHorizontalInset"
    /// Legacy value, still imported so an older settings file round-trips.
    case playerHeaderYOffset = "sylara.ios.playerHeaderYOffset"

    // Sorting
    case librarySort = "sylara.ios.librarySort"
    case favoritesSort = "sylara.ios.favoritesSort"
    case playlistSort = "sylara.ios.playlistSort"

    // Lyrics
    case lyricsFontSize = "sylara.ios.lyricsFontSize"
    case lyricsFontWeight = "sylara.ios.lyricsFontWeight"
    case translationFontSize = "sylara.ios.translationFontSize"
    case translationFontWeight = "sylara.ios.translationFontWeight"
    case showTranslation = "sylara.ios.showTranslation"

    // Playback
    case playbackMode = "sylara.ios.playbackMode"
    case repeatMode = "sylara.ios.repeatMode"
    case playbackRate = "sylara.ios.playbackRate"
    /// Finish of the floating mini player: frosted material or Liquid Glass.
    case miniPlayerMaterial = "sylara.ios.miniPlayerMaterial"
    case lastSongID = "sylara.ios.lastSongID"
    case lastQueueIDs = "sylara.ios.lastQueueIDs"
    case lastSourceQueueIDs = "sylara.ios.lastSourceQueueIDs"
    case lastQueueTitle = "sylara.ios.lastQueueTitle"

    // Lock screen
    case animatedArtworkEnabled = "sylara.ios.animatedArtworkEnabled"
    case lockScreenFullScreenEffect = "sylara.ios.lockScreenFullScreenEffect"

    // Online source
    case onlineSearchEnabled = "sylara.ios.onlineSearchEnabled"
    case onlineAPIBaseURL = "sylara.ios.onlineAPIBaseURL"
    case syncFavoritesToOnlineLiked = "sylara.ios.syncFavoritesToOnlineLiked"
    /// Account metadata and the two role pointers. Non-secret by design: the
    /// cookies live in the keychain, keyed by the slot ids stored here.
    case onlineAccounts = "sylara.ios.online.session.v1"

    /// 局域网同步时广播的本机名称。iOS 16 起 `UIDevice.current.name` 对没有
    /// 相应权限的包只会返回 "iPhone"，所以真名要由用户自己填一次。
    case deviceName = "sylara.ios.deviceName"

    // LAN sync
    case lanSyncEnabled = "sylara.ios.lanSyncEnabled"
    /// This device's stable identity in LAN sync discovery. Random once, kept
    /// forever; the trusted-peer list is written against it.
    case lanSyncSelfKey = "sylara.ios.lanSync.selfKey"
    /// Peer keys that have completed a first manual sync (the trust act).
    case lanSyncTrustedPeers = "sylara.ios.lanSync.trustedPeers"

    // Page background
    case pageBackgroundStyle = "sylara.ios.pageBackgroundStyle"
    case pageBackgroundImageName = "sylara.ios.pageBackgroundImageName"
    case pageBackgroundDim = "sylara.ios.pageBackgroundDim"
    case pageBackgroundLift = "sylara.ios.pageBackgroundLift"
    case pageBackgroundBlur = "sylara.ios.pageBackgroundBlur"
    case pageBackgroundAlbumID = "sylara.ios.pageBackgroundAlbumID"
    case pageBackgroundDailyDayKey = "sylara.ios.pageBackgroundDailyDayKey"
    case pageBackgroundDailyImageName = "sylara.ios.pageBackgroundDailyImageName"

    // Navigation
    case selectedTab = "sylara.ios.selectedTab"

    /// Keys that carry a per-song value, built rather than stored.
    static func lyricsOffset(songID: UUID) -> String {
        "sylara.ios.lyricsOffset.\(songID.uuidString)"
    }
}
