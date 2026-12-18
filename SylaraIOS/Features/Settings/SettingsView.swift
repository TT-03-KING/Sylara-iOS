import SwiftUI

/// App settings, organised by how often a setting is actually touched.
///
/// The screen used to be eight flat sections of mixing switches, sliders, pickers
/// and colour wells, with a second copy of the playback mode and repeat controls
/// already living in the queue panel. Nothing on it was wrong, but everything was
/// at the same depth: four sliders for lyric typography and two sliders for cover
/// styling competed with the handful of settings people come here to change.
///
/// The hierarchy is now:
///
/// * 播放 — mode, repeat, speed, sleep timer. These mirror the controls in the
///   queue panel and the player menu; Settings shows the same values.
/// * 外观与歌词 — theme in place, everything cosmetic one level down.
/// * 资料库 — how the library sorts and how it syncs.
/// * 其他 — backup, logs, launch animation, about.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(OnlineMusicService.self) private var online

    /// The picker has no notion of "how long is left", so it reads as "关闭" when
    /// no timer is armed and remembers the last choice otherwise.
    @State private var lastSleepTimerMinutes = 30
    @State private var isSyncingLikes = false
    @State private var likedSyncNote: String?

    var body: some View {
        Form {
            // The group carries the row surface down to every section, so each
            // row's opaque card becomes translucent while a background is on.
            Group {
                playbackSection
                appearanceSection
                lyricsEntrySection
                librarySection
                otherSection
            }
            .pageRow()
        }
        .pageSurface()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "设置")
            }
        }
        // The tab bar and the mini player float over the content, so the last
        // rows used to end up underneath them ("当前队列" was clipped in half).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: LayoutMetrics.miniPlayerTotalHeight)
                .allowsHitTesting(false)
        }
        // A different source, or turning the feature off, invalidates everything
        // fetched for the previous one — otherwise the shelf keeps showing
        // results from an address the user no longer uses.
        .onChange(of: settings.onlineAPIBaseURL) { _, _ in
            online.clearHome()
        }
        // Landing on Settings refreshes the account (name/avatar/会员) and
        // pulls the cloud "我喜欢的音乐" — the old path piggy-backed on the
        // online home having been loaded, so opening Settings first never
        // synced likes.
        .task {
            guard online.isEnabled else { return }
            await online.refreshAccount()
            await online.pullOnlineLiked()
        }
    }

    // MARK: - 播放

    private var playbackSection: some View {
        @Bindable var settings = settings
        return Section {
            SettingsRow(title: "播放模式") {
                Picker("播放模式", selection: playbackModeBinding) {
                    ForEach(PlaybackMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "循环") {
                Picker("循环", selection: repeatModeBinding) {
                    ForEach(RepeatMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "播放速度") {
                Picker("播放速度", selection: rateBinding) {
                    ForEach(Self.playbackRates, id: \.self) { value in
                        Text(Self.rateTitle(value)).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "自动混音", detail: settings.autoMixMode.detail) {
                Picker("自动混音", selection: $settings.autoMixMode) {
                    ForEach(AutoMixMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            if settings.autoMixMode != .off {
                SettingsRow(title: "过渡时长") {
                    Picker("过渡时长", selection: $settings.playerCrossfadeSeconds) {
                        ForEach([1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 8.0], id: \.self) { seconds in
                            Text("\(Int(seconds)) 秒").tag(seconds)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                SettingsRow(title: "淡化曲线") {
                    Picker("淡化曲线", selection: $settings.autoMixFadeCurve) {
                        ForEach(AutoMixFadeCurve.allCases) { curve in
                            Text(curve.title).tag(curve)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                if settings.autoMixMode == .smart {
                    SettingsRow(title: "尾部裁切", detail: "提前结束旧曲，减少拖尾") {
                        Picker("尾部裁切", selection: $settings.autoMixTailCutSeconds) {
                            ForEach([0.0, 2.0, 4.0, 8.0], id: \.self) { seconds in
                                Text(seconds == 0 ? "关闭" : "\(Int(seconds)) 秒").tag(seconds)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    SettingsRow(title: "跳过安静开头") {
                        Toggle("跳过安静开头", isOn: $settings.autoMixSkipQuietOpening)
                            .labelsHidden()
                    }
                    SettingsRow(title: "节拍匹配") {
                        Toggle("节拍匹配", isOn: $settings.autoMixTempoMatching)
                            .labelsHidden()
                    }
                }
            }
            SettingsRow(title: "动态封面", detail: "实验性，仅 iPhone 竖屏播放页") {
                Toggle("动态封面", isOn: $settings.motionArtworkEnabled)
                    .labelsHidden()
            }
            SettingsRow(title: "锁屏封面实验", detail: "A/B/C 真机对照，实验用") {
                Picker("锁屏封面实验", selection: $settings.animatedArtworkTestVariant) {
                    Text("关闭").tag("off")
                    Text("A · 封面铺满画布").tag("A")
                    Text("B · 洋红标记带").tag("B")
                    Text("C · 氛围带融合").tag("C")
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "Wi-Fi 在线音质", detail: "当前：\(settings.wifiStreamQuality.title)") {
                Picker("Wi-Fi 在线音质", selection: $settings.wifiStreamQuality) {
                    ForEach(StreamQualityPreference.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "蜂窝在线音质", detail: "当前：\(settings.cellularStreamQuality.title)") {
                Picker("蜂窝在线音质", selection: $settings.cellularStreamQuality) {
                    ForEach(StreamQualityPreference.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            SettingsRow(title: "定时停止", detail: player.sleepTimerEndDate == nil ? nil : "已设置") {
                Picker("定时停止", selection: sleepTimerBinding) {
                    Text("关闭").tag(0)
                    ForEach([15, 30, 45, 60], id: \.self) { minutes in
                        Text("\(minutes) 分钟后").tag(minutes)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        } header: {
            Text("播放")
        }
    }

    /// `player.playbackMode` is the live value; `settings.defaultPlaybackMode` is
    /// what the next launch starts with. Writing both keeps them from drifting.
    private var playbackModeBinding: Binding<PlaybackMode> {
        Binding(
            get: { player.playbackMode },
            set: { mode in
                player.playbackMode = mode
                settings.defaultPlaybackMode = mode
            }
        )
    }

    private var repeatModeBinding: Binding<RepeatMode> {
        Binding(
            get: { player.repeatMode },
            set: { player.repeatMode = $0 }
        )
    }

    private var rateBinding: Binding<Double> {
        Binding(
            get: { player.rate },
            set: { player.setRate($0) }
        )
    }

    /// The picker has no notion of "how long is left", so it reads as "关闭"
    /// when no timer is armed and keeps the last choice otherwise.
    private var sleepTimerBinding: Binding<Int> {
        Binding(
            get: {
                player.sleepTimerEndDate == nil ? 0 : lastSleepTimerMinutes
            },
            set: { minutes in
                if minutes == 0 {
                    player.cancelSleepTimer()
                } else {
                    lastSleepTimerMinutes = minutes
                    player.setSleepTimer(minutes: minutes)
                }
            }
        )
    }

    private static let playbackRates: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private static func rateTitle(_ value: Double) -> String {
        value == 1 ? "正常" : String(format: "%.2g×", value)
    }

    // MARK: - 外观

    /// 主题并进外观这一张卡里：它本来就是一个外观选项，单独占一张卡只是多一道
    /// 卡与卡之间的断口。改成和「播放条质感」同一种菜单行后，这张卡只剩三行，
    /// 读起来是一个整体。
    ///
    /// 每条行都必须走 `pageRow()`：漏掉的那几行会用回不透明的卡片底色，在自定义
    /// 页面背景下显出一道道发丝线。
    private var appearanceSection: some View {
        @Bindable var settings = settings

        return Section("外观") {
            SettingsRow(title: "主题") {
                Picker("主题", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Text(appearance.title).tag(appearance)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .pageRow()

            SettingsRow(title: "播放条质感") {
                Picker("播放条质感", selection: $settings.miniPlayerMaterial) {
                    ForEach(PlayerPanelMaterial.allCases) { material in
                        Text(material.title).tag(material)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(!PlayerPanelMaterial.supportsLiquidGlass)
            }
            .pageRow()

            // 「锁屏全屏特效」和「收藏同步到在线喜欢」都不再有开关：两件事
            // 都是默认且唯一的行为，摆一个永远开着的开关只会让人以为能关。
            NavigationLink {
                PageBackgroundSettingsView()
            } label: {
                SettingsLinkRow(
                    title: "页面背景",
                    summary: settings.pageBackgroundStyle.title
                )
            }
            .pageRow()
        }
    }

    // MARK: - 歌词

    private var lyricsEntrySection: some View {
        @Bindable var settings = settings

        return Section("歌词") {
            SettingsRow(title: "显示翻译") {
                Toggle("显示翻译", isOn: $settings.showTranslation)
                    .labelsHidden()
            }

            NavigationLink {
                LyricsStyleView()
            } label: {
                SettingsLinkRow(
                    title: "歌词样式",
                    summary: "\(Int(settings.lyricsFontSize))pt · 字重 \(settings.lyricsFontWeight)"
                )
            }
            .pageRow()
        }
    }

    // MARK: - 资料库

    private var librarySection: some View {
        @Bindable var settings = settings

        return Section("资料库") {
            SettingsRow(title: "默认排序") {
                Picker("默认排序", selection: $settings.librarySort) {
                    ForEach(LibrarySort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .onChange(of: settings.librarySort) { _, _ in
                library.noteSortPreferenceChanged()
            }

            SettingsRow(title: "喜爱排序") {
                Picker("喜爱排序", selection: $settings.favoritesSort) {
                    ForEach(FavoritesSort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .onChange(of: settings.favoritesSort) { _, _ in
                library.noteSortPreferenceChanged()
            }

            SettingsRow(title: "歌单排序") {
                Picker("歌单排序", selection: $settings.playlistSort) {
                    ForEach(PlaylistSort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .onChange(of: settings.playlistSort) { _, _ in
                library.noteSortPreferenceChanged()
            }

            Button {
                Task { await runLikedSync() }
            } label: {
                HStack {
                    Text("立即同步在线喜欢")
                        .foregroundStyle(.primary)
                    Spacer()
                    if isSyncingLikes {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSyncingLikes)
            .pageRow()
        }
    }

    private func runLikedSync() async {
        guard !isSyncingLikes else { return }
        isSyncingLikes = true
        likedSyncNote = "同步中…"
        await online.pullOnlineLiked(force: true)
        likedSyncNote = "已同步 · \(Self.clockText())"
        isSyncingLikes = false
    }

    private static func clockText() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: Date())
    }

    // MARK: - 在线音乐

    /// One line that answers "which account, and whose membership".
    ///
    /// The row used to show the signed-in name only, which said nothing about
    /// the case this app now supports: browsing as one account while streaming
    /// with another. Saying both makes the state visible without opening the
    /// account screen.
    private var accountSummary: String {
        guard let content = online.session.contentAccount else {
            return "未登录，会员歌曲只能试听"
        }
        if let playback = online.session.playbackAccount,
           playback.slot != content.slot,
           playback.isMemberEntitled {
            return "\(content.displayName) · 播放用 \(playback.displayName) 的会员"
        }
        if let label = content.vipLevel.label {
            return "\(content.displayName) · \(label)"
        }
        return content.displayName
    }

    // MARK: - 其他

    private var otherSection: some View {
        Section("其他") {
            NavigationLink {
                DataBackupView()
            } label: {
                SettingsLinkRow(
                    title: "数据与备份",
                    summary: "同步媒体库、导入导出设置、导出日志"
                )
            }
            .pageRow()

            NavigationLink {
                AboutView()
            } label: {
                SettingsLinkRow(
                    title: "关于 Sylara",
                    summary: "版本 \(Self.appVersion)"
                )
            }
            .pageRow()
        }
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
}
