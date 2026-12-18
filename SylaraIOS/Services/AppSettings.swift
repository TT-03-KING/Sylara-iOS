import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class AppSettings {
    var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: SettingKey.appearance.rawValue) }
    }
    var launchAnimationDuration: Double {
        didSet { defaults.set(launchAnimationDuration, forKey: SettingKey.launchAnimationDuration.rawValue) }
    }
    var showLaunchProgress: Bool {
        didSet { defaults.set(showLaunchProgress, forKey: SettingKey.showLaunchProgress.rawValue) }
    }
    var defaultPlaybackMode: PlaybackMode {
        didSet { defaults.set(defaultPlaybackMode.rawValue, forKey: SettingKey.playbackMode.rawValue) }
    }
    /// Finish of the floating mini player.
    ///
    /// Stored as a preference rather than picked automatically: Liquid Glass is
    /// a taste, not an upgrade — over a busy cover it can read as busier than
    /// the flat frosted panel, and the panel is on screen constantly.
    var miniPlayerMaterial: PlayerPanelMaterial {
        didSet { defaults.set(miniPlayerMaterial.rawValue, forKey: SettingKey.miniPlayerMaterial.rawValue) }
    }
    /// 歌曲间的交叉淡入淡出时长（秒）。0 = 关闭；开启后自动切歌与手动切歌都会
    /// 让旧播放器先行淡出、新播放器同步淡入。
    var playerCrossfadeSeconds: Double {
        didSet { defaults.set(playerCrossfadeSeconds, forKey: SettingKey.playerCrossfadeSeconds.rawValue) }
    }
    var autoMixMode: AutoMixMode {
        didSet {
            defaults.set(autoMixMode.rawValue, forKey: SettingKey.autoMixMode.rawValue)
            if autoMixMode != .off, playerCrossfadeSeconds <= 0 {
                playerCrossfadeSeconds = 4
            }
        }
    }
    var autoMixFadeCurve: AutoMixFadeCurve {
        didSet { defaults.set(autoMixFadeCurve.rawValue, forKey: SettingKey.autoMixFadeCurve.rawValue) }
    }
    var autoMixTailCutSeconds: Double {
        didSet { defaults.set(autoMixTailCutSeconds, forKey: SettingKey.autoMixTailCutSeconds.rawValue) }
    }
    var autoMixSkipQuietOpening: Bool {
        didSet { defaults.set(autoMixSkipQuietOpening, forKey: SettingKey.autoMixSkipQuietOpening.rawValue) }
    }
    var autoMixTempoMatching: Bool {
        didSet { defaults.set(autoMixTempoMatching, forKey: SettingKey.autoMixTempoMatching.rawValue) }
    }
    var autoMixMaxTempoAdjustPercent: Double {
        didSet { defaults.set(autoMixMaxTempoAdjustPercent, forKey: SettingKey.autoMixMaxTempoAdjustPercent.rawValue) }
    }

    var autoMixConfiguration: AutoMixConfiguration {
        AutoMixConfiguration(
            mode: autoMixMode,
            transitionDuration: playerCrossfadeSeconds > 0 ? playerCrossfadeSeconds : 4,
            fadeCurve: autoMixFadeCurve,
            tailCutSeconds: autoMixTailCutSeconds,
            skipQuietOpening: autoMixSkipQuietOpening,
            tempoMatching: autoMixTempoMatching,
            maxTempoAdjustPercent: autoMixMaxTempoAdjustPercent
        )
    }
    /// Wi-Fi 下的在线音质上限。默认 Hi-Res；慢网可在设置里降到「较高」。
    var wifiStreamQuality: StreamQualityPreference {
        didSet { defaults.set(wifiStreamQuality.rawValue, forKey: SettingKey.wifiStreamQuality.rawValue) }
    }
    /// 蜂窝网络下的在线音质上限。默认「较高」，避免大文件长时间缓冲。
    var cellularStreamQuality: StreamQualityPreference {
        didSet { defaults.set(cellularStreamQuality.rawValue, forKey: SettingKey.cellularStreamQuality.rawValue) }
    }
    var lyricsFontSize: Double {
        didSet { defaults.set(lyricsFontSize, forKey: SettingKey.lyricsFontSize.rawValue) }
    }
    var lyricsFontWeight: Int {
        didSet { defaults.set(lyricsFontWeight, forKey: SettingKey.lyricsFontWeight.rawValue) }
    }
    var translationFontSize: Double {
        didSet { defaults.set(translationFontSize, forKey: SettingKey.translationFontSize.rawValue) }
    }
    var translationFontWeight: Int {
        didSet { defaults.set(translationFontWeight, forKey: SettingKey.translationFontWeight.rawValue) }
    }
    var showTranslation: Bool {
        didSet { defaults.set(showTranslation, forKey: SettingKey.showTranslation.rawValue) }
    }
    var artworkCornerRadius: Double {
        didSet { defaults.set(artworkCornerRadius, forKey: SettingKey.artworkCornerRadius.rawValue) }
    }
    var gridDensity: GridDensity {
        didSet { defaults.set(gridDensity.rawValue, forKey: SettingKey.gridDensity.rawValue) }
    }
    var librarySort: LibrarySort {
        didSet { defaults.set(librarySort.rawValue, forKey: SettingKey.librarySort.rawValue) }
    }
    /// Sort for the 喜爱 tab. `.followLibrary` keeps the previous behaviour where
    /// the tab mirrored the library's order, so an existing user sees no change
    /// until they deliberately pick something else.
    var favoritesSort: FavoritesSort {
        didSet { defaults.set(favoritesSort.rawValue, forKey: SettingKey.favoritesSort.rawValue) }
    }
    /// Sort for a playlist's songs. `.manual` is the order the user added them in,
    /// which is what the playlist used to always be.
    var playlistSort: PlaylistSort {
        didSet { defaults.set(playlistSort.rawValue, forKey: SettingKey.playlistSort.rawValue) }
    }
    /// Vertical rhythm of the player's bottom chrome. Still read by the player,
    /// but no longer exposed as a slider: the default suits every device and the
    /// control was noise.
    var playerBottomSpacing: Double {
        didSet { defaults.set(playerBottomSpacing, forKey: SettingKey.playerBottomSpacing.rawValue) }
    }
    /// Horizontal inset of the mini player. Kept for imported settings from
    /// older versions; the player uses the default when unset.
    var miniPlayerHorizontalInset: Double {
        didSet { defaults.set(miniPlayerHorizontalInset, forKey: SettingKey.miniPlayerHorizontalInset.rawValue) }
    }
    var playerTextColorHex: String {
        didSet { defaults.set(playerTextColorHex, forKey: SettingKey.playerTextColorHex.rawValue) }
    }
    var playerTextWeight: Int {
        didSet { defaults.set(playerTextWeight, forKey: SettingKey.playerTextWeight.rawValue) }
    }
    /// Legacy value from the old "player layout" sliders. It is still imported and
    /// exported so an older settings file round-trips, but the player no longer
    /// applies it: a stale offset (33pt in the field) pushed the floating dismiss
    /// control down onto the cover.
    var playerHeaderYOffset: Double {
        didSet { defaults.set(playerHeaderYOffset, forKey: SettingKey.playerHeaderYOffset.rawValue) }
    }
    var animatedArtworkEnabled: Bool {
        didSet { defaults.set(animatedArtworkEnabled, forKey: SettingKey.animatedArtworkEnabled.rawValue) }
    }
    /// 锁屏动画封面合成实验档位：off（正常管线）/ A（封面铺满画布）/ B（居中+洋红标记带）/ C（居中+氛围带）。
    /// 切换档位立即生效——档位在 payload 签名里，变化会重建 nowPlayingInfo。
    var animatedArtworkTestVariant: String {
        didSet { defaults.set(animatedArtworkTestVariant, forKey: SettingKey.animatedArtworkTestVariant.rawValue) }
    }
    /// 实验性动态封面：用歌名/歌手/专辑在 Apple Music 网页匹配并下载动态封面。
    var motionArtworkEnabled: Bool {
        didSet { defaults.set(motionArtworkEnabled, forKey: SettingKey.motionArtworkEnabled.rawValue) }
    }
    /// Full-screen lock screen effect from the cover. Only iOS 26 and later can
    /// draw it; the flag itself is now fixed at `true` (the switch is gone).
    var lockScreenFullScreenEffect: Bool {
        didSet { defaults.set(lockScreenFullScreenEffect, forKey: SettingKey.lockScreenFullScreenEffect.rawValue) }
    }

    /// Whether the 搜索 screen talks to an online source at all.
    ///
    /// Off by default. An app that starts calling a third-party endpoint on the
    /// first launch, without the user asking for it, is not a reasonable
    /// default — and while it is off the search screen stays a pure local
    /// experience with no network traffic.
    var onlineSearchEnabled: Bool {
        didSet { defaults.set(onlineSearchEnabled, forKey: SettingKey.onlineSearchEnabled.rawValue) }
    }

    /// Base address of the online source.
    ///
    /// Configurable rather than compiled in: the public endpoints move without
    /// notice, and a user who runs their own mirror should not need a new build.
    var onlineAPIBaseURL: String {
        didSet { defaults.set(onlineAPIBaseURL, forKey: SettingKey.onlineAPIBaseURL.rawValue) }
    }
    /// 收藏时同步写入网易云「我喜欢的音乐」。现在是恒开行为（开关已去掉），
    /// 字段只为旧导出文件的兼容而保留。
    var syncFavoritesToOnlineLiked: Bool {
        didSet { defaults.set(syncFavoritesToOnlineLiked, forKey: SettingKey.syncFavoritesToOnlineLiked.rawValue) }
    }

    /// 局域网同步时广播的本机名称。空字符串表示「用系统推断的默认名」。
    ///
    /// 需要用户能改，是因为 iOS 16 起 `UIDevice.current.name` 对没有相应权限
    /// 的包只会返回 "iPhone"/"iPad"——个人自签永远拿不到真实设备名，两台手机
    /// 于是在列表里都叫 "iPhone"，根本分不出哪台是哪台。
    ///
    /// 不进导出文件：这是这台设备的名字，挪到另一台上只会有两个同名设备。
    var deviceName: String {
        didSet { defaults.set(deviceName, forKey: SettingKey.deviceName.rawValue) }
    }

    /// What sits behind every page.
    var pageBackgroundStyle: PageBackgroundStyle {
        didSet { defaults.set(pageBackgroundStyle.rawValue, forKey: SettingKey.pageBackgroundStyle.rawValue) }
    }

    /// File name of the chosen background inside `AppDirectories.backgroundsDirectory`.
    ///
    /// Only the name is stored, never the image bytes: a photo in `UserDefaults`
    /// would bloat the settings file it is exported into.
    var pageBackgroundImageName: String? {
        didSet {
            if let name = pageBackgroundImageName {
                defaults.set(name, forKey: SettingKey.pageBackgroundImageName.rawValue)
            } else {
                defaults.removeObject(forKey: SettingKey.pageBackgroundImageName.rawValue)
            }
        }
    }
    /// 每日轮换的相簿。nil 表示关闭轮换，纯手动选图。相簿的 localIdentifier
    /// 本身不含隐私内容，可以进导出文件；指向的相簿在另一台设备上多半不存在，
    /// 服务会在导出失败时安静地关掉轮换。
    var pageBackgroundAlbumID: String? {
        didSet {
            if let id = pageBackgroundAlbumID, !id.isEmpty {
                defaults.set(id, forKey: SettingKey.pageBackgroundAlbumID.rawValue)
            } else {
                defaults.removeObject(forKey: SettingKey.pageBackgroundAlbumID.rawValue)
            }
        }
    }

    /// Black scrim over the background, 0...0.7. Only used in dark mode, where
    /// the text on top is light.
    var pageBackgroundDim: Double {
        didSet { defaults.set(pageBackgroundDim, forKey: SettingKey.pageBackgroundDim.rawValue) }
    }

    /// White scrim over the background, 0...0.7. The light-mode counterpart of
    /// `pageBackgroundDim`: dark text needs the picture lightened, and darkening
    /// it is what made the text hard to read in the first place.
    var pageBackgroundLift: Double {
        didSet { defaults.set(pageBackgroundLift, forKey: SettingKey.pageBackgroundLift.rawValue) }
    }

    /// Blur radius applied to the background, 0...30.
    var pageBackgroundBlur: Double {
        didSet { defaults.set(pageBackgroundBlur, forKey: SettingKey.pageBackgroundBlur.rawValue) }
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
        appearance = AppAppearance(rawValue: defaults.string(forKey: SettingKey.appearance.rawValue) ?? "") ?? .system
        launchAnimationDuration = defaults.object(forKey: SettingKey.launchAnimationDuration.rawValue) as? Double ?? 0.7
        showLaunchProgress = defaults.object(forKey: SettingKey.showLaunchProgress.rawValue) as? Bool ?? false
        defaultPlaybackMode = PlaybackMode.stored(
            defaults.string(forKey: SettingKey.playbackMode.rawValue)
        )
        miniPlayerMaterial = PlayerPanelMaterial(
            rawValue: defaults.string(forKey: SettingKey.miniPlayerMaterial.rawValue) ?? ""
        ) ?? .frosted
        let storedCrossfadeSeconds = defaults.object(forKey: SettingKey.playerCrossfadeSeconds.rawValue)
            as? Double ?? 0
        playerCrossfadeSeconds = storedCrossfadeSeconds
        if let raw = defaults.string(forKey: SettingKey.autoMixMode.rawValue),
           let stored = AutoMixMode(rawValue: raw) {
            autoMixMode = stored
        } else {
            // 旧版本只有时长开关：开着就迁移为固定交叉淡化。
            autoMixMode = storedCrossfadeSeconds > 0 ? .fixed : .off
        }
        autoMixFadeCurve = AutoMixFadeCurve(
            rawValue: defaults.string(forKey: SettingKey.autoMixFadeCurve.rawValue) ?? ""
        ) ?? .equalPower
        autoMixTailCutSeconds = defaults.object(forKey: SettingKey.autoMixTailCutSeconds.rawValue)
            as? Double ?? 0
        autoMixSkipQuietOpening = defaults.object(forKey: SettingKey.autoMixSkipQuietOpening.rawValue)
            as? Bool ?? false
        autoMixTempoMatching = defaults.object(forKey: SettingKey.autoMixTempoMatching.rawValue)
            as? Bool ?? false
        autoMixMaxTempoAdjustPercent = defaults.object(forKey: SettingKey.autoMixMaxTempoAdjustPercent.rawValue)
            as? Double ?? 6
        wifiStreamQuality = StreamQualityPreference.stored(
            defaults.string(forKey: SettingKey.wifiStreamQuality.rawValue)
        )
        cellularStreamQuality = defaults.string(forKey: SettingKey.cellularStreamQuality.rawValue)
            .flatMap(StreamQualityPreference.init(rawValue:)) ?? .exhigh
        lyricsFontSize = defaults.object(forKey: SettingKey.lyricsFontSize.rawValue) as? Double ?? 22
        lyricsFontWeight = defaults.object(forKey: SettingKey.lyricsFontWeight.rawValue) as? Int ?? 800
        translationFontSize = defaults.object(forKey: SettingKey.translationFontSize.rawValue) as? Double ?? 16
        translationFontWeight = defaults.object(forKey: SettingKey.translationFontWeight.rawValue) as? Int ?? 600
        showTranslation = defaults.object(forKey: SettingKey.showTranslation.rawValue) as? Bool ?? true
        artworkCornerRadius = defaults.object(forKey: SettingKey.artworkCornerRadius.rawValue) as? Double ?? 10
        gridDensity = GridDensity(rawValue: defaults.string(forKey: SettingKey.gridDensity.rawValue) ?? "") ?? .compact
        librarySort = Self.storedLibrarySort(defaults.string(forKey: SettingKey.librarySort.rawValue))
        favoritesSort = FavoritesSort(rawValue: defaults.string(forKey: SettingKey.favoritesSort.rawValue) ?? "")
            ?? .followLibrary
        playlistSort = PlaylistSort(rawValue: defaults.string(forKey: SettingKey.playlistSort.rawValue) ?? "")
            ?? .manual
        playerBottomSpacing = defaults.object(forKey: SettingKey.playerBottomSpacing.rawValue) as? Double ?? 26
        miniPlayerHorizontalInset = defaults.object(forKey: SettingKey.miniPlayerHorizontalInset.rawValue) as? Double ?? 14
        playerTextColorHex = defaults.string(forKey: SettingKey.playerTextColorHex.rawValue) ?? "#FFFFFF"
        playerTextWeight = defaults.object(forKey: SettingKey.playerTextWeight.rawValue) as? Int ?? 800
        playerHeaderYOffset = defaults.object(forKey: SettingKey.playerHeaderYOffset.rawValue) as? Double ?? 0
        animatedArtworkEnabled = defaults.object(forKey: SettingKey.animatedArtworkEnabled.rawValue) as? Bool ?? true
        animatedArtworkTestVariant = defaults.string(forKey: SettingKey.animatedArtworkTestVariant.rawValue) ?? "off"
        motionArtworkEnabled = defaults.object(forKey: SettingKey.motionArtworkEnabled.rawValue) as? Bool ?? true
        // 锁屏全屏特效与「收藏同步到在线喜欢」都已去掉开关，恒为开。键保留只为
        // 兼容旧导出文件；读到的旧值一律忽略，否则一台机器上关过一次就再也回
        // 不到默认状态。
        lockScreenFullScreenEffect = true
        // 在线搜索现在是基础能力，永远开启；键保留只为兼容旧导出文件。
        onlineSearchEnabled = true
        onlineAPIBaseURL = defaults.string(forKey: SettingKey.onlineAPIBaseURL.rawValue) ?? "https://music.163.com"
        syncFavoritesToOnlineLiked = true
        deviceName = defaults.string(forKey: SettingKey.deviceName.rawValue) ?? ""
        pageBackgroundStyle = PageBackgroundStyle(
            rawValue: defaults.string(forKey: SettingKey.pageBackgroundStyle.rawValue) ?? ""
        ) ?? .system
        pageBackgroundImageName = defaults.string(forKey: SettingKey.pageBackgroundImageName.rawValue)
        pageBackgroundAlbumID = defaults.string(forKey: SettingKey.pageBackgroundAlbumID.rawValue)
        pageBackgroundDim = defaults.object(forKey: SettingKey.pageBackgroundDim.rawValue) as? Double ?? 0.35
        pageBackgroundLift = defaults.object(forKey: SettingKey.pageBackgroundLift.rawValue) as? Double ?? 0.15
        pageBackgroundBlur = defaults.object(forKey: SettingKey.pageBackgroundBlur.rawValue) as? Double ?? 12
    }

    /// What a settings export carries.
    ///
    /// Deliberately **without** the page background: a wallpaper is a personal
    /// picture of this device, it is the largest thing in the file, and the name
    /// it is stored under means nothing on another phone. Leaving the five
    /// fields out means an import keeps whatever background the receiving
    /// device already had (`apply` treats a missing value as "leave it").
    func snapshot() -> AppSettingsSnapshot {
        AppSettingsSnapshot(
            appearance: appearance.rawValue,
            launchAnimationDuration: launchAnimationDuration,
            showLaunchProgress: showLaunchProgress,
            defaultPlaybackMode: defaultPlaybackMode.rawValue,
            miniPlayerMaterial: miniPlayerMaterial.rawValue,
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
            lockScreenFullScreenEffect: lockScreenFullScreenEffect,
            onlineSearchEnabled: onlineSearchEnabled,
            onlineAPIBaseURL: onlineAPIBaseURL,
            syncFavoritesToOnlineLiked: syncFavoritesToOnlineLiked,
            pageBackgroundStyle: nil,
            pageBackgroundImageName: nil,
            pageBackgroundDim: nil,
            pageBackgroundLift: nil,
            pageBackgroundBlur: nil,
            playerCrossfadeSeconds: nil
        )
    }

    func apply(_ snapshot: AppSettingsSnapshot) {
        appearance = AppAppearance(rawValue: snapshot.appearance) ?? appearance
        launchAnimationDuration = min(4, max(0.5, snapshot.launchAnimationDuration))
        showLaunchProgress = snapshot.showLaunchProgress
        // `stored` rather than `init(rawValue:)`: an exported file from an older
        // build may say "trueRandom", a mode that no longer exists.
        defaultPlaybackMode = PlaybackMode.stored(snapshot.defaultPlaybackMode)
        miniPlayerMaterial = snapshot.miniPlayerMaterial
            .flatMap(PlayerPanelMaterial.init(rawValue:)) ?? miniPlayerMaterial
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
        // 两个恒开的项：导入旧文件时也不接受 false。
        lockScreenFullScreenEffect = true
        syncFavoritesToOnlineLiked = true
        if let baseURL = snapshot.onlineAPIBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !baseURL.isEmpty {
            onlineAPIBaseURL = baseURL
        }
        pageBackgroundStyle = snapshot.pageBackgroundStyle
            .flatMap(PageBackgroundStyle.init(rawValue:)) ?? pageBackgroundStyle
        // The image file itself is not in the settings file, so an imported name
        // from another device simply will not resolve — the layer falls back to
        // the plain background in that case.
        pageBackgroundImageName = snapshot.pageBackgroundImageName ?? pageBackgroundImageName
        pageBackgroundDim = min(0.7, max(0, snapshot.pageBackgroundDim ?? pageBackgroundDim))
        pageBackgroundLift = min(0.7, max(0, snapshot.pageBackgroundLift ?? pageBackgroundLift))
        pageBackgroundBlur = min(30, max(0, snapshot.pageBackgroundBlur ?? pageBackgroundBlur))
        playerCrossfadeSeconds = min(5, max(0, snapshot.playerCrossfadeSeconds ?? playerCrossfadeSeconds))
    }

    /// Restores every setting to the value a fresh install would read. The
    /// caller removes the app's UserDefaults domain first, then this writes the
    /// defaults back so the in-memory @Observable properties and the persisted
    /// values agree.
    func resetToDefaults() {
        apply(Self.defaultSnapshot)
        wifiStreamQuality = .hires
        cellularStreamQuality = .exhigh
        motionArtworkEnabled = true
        autoMixMode = .off
        autoMixFadeCurve = .equalPower
        autoMixTailCutSeconds = 0
        autoMixSkipQuietOpening = false
        autoMixTempoMatching = false
        autoMixMaxTempoAdjustPercent = 6
    }

    private static let defaultSnapshot = AppSettingsSnapshot(
        appearance: AppAppearance.system.rawValue,
        launchAnimationDuration: 0.7,
        showLaunchProgress: false,
        defaultPlaybackMode: PlaybackMode.random.rawValue,
        miniPlayerMaterial: PlayerPanelMaterial.frosted.rawValue,
        lyricsFontSize: 22,
        lyricsFontWeight: 800,
        translationFontSize: 16,
        translationFontWeight: 600,
        showTranslation: true,
        artworkCornerRadius: 10,
        gridDensity: GridDensity.compact.rawValue,
        librarySort: LibrarySort.recent.rawValue,
        favoritesSort: FavoritesSort.followLibrary.rawValue,
        playlistSort: PlaylistSort.manual.rawValue,
        playerBottomSpacing: 26,
        miniPlayerHorizontalInset: 14,
        playerTextColorHex: "#FFFFFF",
        playerTextWeight: 800,
        playerHeaderYOffset: 0,
        animatedArtworkEnabled: true,
        lockScreenFullScreenEffect: true,
        onlineSearchEnabled: true,
        onlineAPIBaseURL: "https://music.163.com",
        pageBackgroundStyle: PageBackgroundStyle.system.rawValue,
        pageBackgroundImageName: nil,
        pageBackgroundDim: 0.35,
        pageBackgroundLift: 0.15,
        pageBackgroundBlur: 12,
        playerCrossfadeSeconds: 0
    )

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

/// What fills the area behind every page.
///
/// `system` is the plain window background — the app looked like this before
/// backgrounds existed, and it stays the default so nothing changes for anyone
/// who does not go looking for the setting.
enum PageBackgroundStyle: String, Codable, CaseIterable, Identifiable {
    case system
    case image
    case artwork

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .image: return "自定义图片"
        case .artwork: return "跟随封面"
        }
    }
}

/// How the floating mini player panel is finished.
///
/// Two looks, one of which only exists from iOS 26 on. The frosted material is
/// the finish this app has always had and stays the default: Liquid Glass is a
/// taste, and it is the kind of taste that depends on the cover behind it.
enum PlayerPanelMaterial: String, Codable, CaseIterable, Identifiable {
    case frosted
    case liquidGlass

    var id: String { rawValue }

    var title: String {
        switch self {
        case .frosted: return "磨砂玻璃"
        case .liquidGlass: return "液态玻璃"
        }
    }

    /// Whether this system can draw Liquid Glass at all.
    ///
    /// The preference is still stored on older systems — it is user state, and
    /// dropping it on a device that cannot show it would lose the choice when
    /// the same iCloud backup lands on a newer phone.
    static var supportsLiquidGlass: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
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
        case .recent: return "最近收藏"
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

/// Every key lives in `SettingKey`. The old `defaultPlaybackMode` key is read
/// through `SettingKey.playbackMode`: both always described the same setting,
/// and two names for one value meant the Playback section and the queue panel
/// could disagree.
