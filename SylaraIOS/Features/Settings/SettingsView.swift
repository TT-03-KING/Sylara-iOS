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
    @State private var showsOnlineLogin = false
    @State private var isRunningSelfCheck = false
    @State private var selfCheckReport: String?

    var body: some View {
        Form {
            // The group carries the row surface down to every section, so each
            // row's opaque card becomes translucent while a background is on.
            Group {
                playbackSection
                appearanceSection
                lyricsEntrySection
                librarySection
                onlineSection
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
        .sheet(isPresented: $showsOnlineLogin) {
            OnlineLoginSheet()
        }
        // A different source, or turning the feature off, invalidates everything
        // fetched for the previous one — otherwise the shelf keeps showing
        // results from an address the user no longer uses.
        .onChange(of: settings.onlineAPIBaseURL) { _, _ in
            online.clearHome()
        }
        .onChange(of: settings.onlineSearchEnabled) { _, enabled in
            online.clearHome()
            if enabled { Task { await online.loadHome(force: true) } }
        }
        .alert(
            "连接自检",
            isPresented: Binding(
                get: { selfCheckReport != nil },
                set: { if !$0 { selfCheckReport = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(selfCheckReport ?? "")
        }
    }

    // MARK: - 播放

    private var playbackSection: some View {
        Section {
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
        } footer: {
            Text("和播放队列面板、播放器菜单里的是同一组设置，改一处三处自动同步。")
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

    private var appearanceSection: some View {
        @Bindable var settings = settings

        return Group {
            Section("外观") {
                Picker("主题", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { appearance in
                        Label(appearance.title, systemImage: appearance.icon).tag(appearance)
                    }
                }
                .pickerStyle(.inline)
                .pageRow()

                if settings.supportsLockScreenFullScreenEffect {
                    SettingsRow(
                        title: "锁屏全屏特效",
                        detail: "用当前封面作为锁屏全屏背景"
                    ) {
                        Toggle("锁屏全屏特效", isOn: $settings.lockScreenFullScreenEffect)
                            .labelsHidden()
                            .onChange(of: settings.lockScreenFullScreenEffect) { _, _ in
                                player.refreshNowPlaying()
                            }
                    }
                }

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

            Section {
                VStack(alignment: .leading, spacing: Sp.xs) {
                    HStack {
                        Text("毛玻璃强度")
                        Spacer()
                        Text("\(Int(settings.miniPlayerFrost.rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settings.miniPlayerFrost, in: 0...100, step: 1)
                        .accessibilityLabel("迷你播放栏毛玻璃强度")
                }
                .pageRow()

                VStack(alignment: .leading, spacing: Sp.xs) {
                    HStack {
                        Text("面板浓度")
                        Spacer()
                        Text("\(Int((settings.miniPlayerOpacity * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settings.miniPlayerOpacity, in: 0...0.7, step: 0.01)
                        .accessibilityLabel("迷你播放栏面板浓度")
                }
                .pageRow()

                Button("恢复默认") {
                    settings.miniPlayerFrost = 45
                    settings.miniPlayerOpacity = 0.12
                }
                .pageRow()
            } header: {
                Text("迷你播放栏")
            } footer: {
                Text("使用 iPhone 系统毛玻璃：从超薄到超厚五档连续过渡，实时模糊身后的壁纸。面板浓度只调玻璃底色深浅。")
            }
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
        }
    }

    // MARK: - 在线音乐

    /// Off by default, and the address stays editable.
    ///
    /// The endpoints behind an online source are not something this app
    /// controls: they move, they rate-limit, and a user who runs a mirror
    /// should be able to point at it without waiting for a release.
    private var onlineSection: some View {
        @Bindable var settings = settings

        return Section {
            SettingsRow(
                title: "在线搜索",
                detail: "在「搜索」页查找在线歌曲"
            ) {
                Toggle("在线搜索", isOn: $settings.onlineSearchEnabled)
                    .labelsHidden()
            }

            SettingsRow(
                title: "账号",
                detail: online.session.isLoggedIn
                    ? (online.account?.displayName ?? "已登录")
                    : "未登录，部分歌曲无法播放"
            ) {
                HStack(spacing: Sp.s) {
                    if online.session.isLoggedIn, online.account != nil {
                        VipBadge(level: online.account?.vipLevel ?? .none)
                    }
                    Button(online.session.isLoggedIn ? "退出" : "登录") {
                        if online.session.isLoggedIn {
                            Task { @MainActor in
                                await online.session.signOut()
                                // Cached results belong to the account that
                                // produced them; keeping them after a logout
                                // would show rows the new session cannot play.
                                online.clear()
                                online.clearHome()
                            }
                        } else {
                            showsOnlineLogin = true
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .disabled(!settings.onlineSearchEnabled)

            SettingsRow(title: "音源地址") {
                TextField("https://music.163.com", text: $settings.onlineAPIBaseURL)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }
            .disabled(!settings.onlineSearchEnabled)

            // Says *why* the address cannot be used instead of letting the search
            // page claim nothing is configured.
            if settings.onlineSearchEnabled, let issue = online.configurationIssue {
                Text(issue)
                    .font(Ty.caption)
                    .foregroundStyle(.red)
            }

            SettingsRow(
                title: "连接自检",
                detail: "逐个检查搜索、直链和歌词接口"
            ) {
                Button(isRunningSelfCheck ? "检查中…" : "开始") {
                    isRunningSelfCheck = true
                    Task { @MainActor in
                        // Reset on every exit path. A flag left true by an early
                        // return disabled the button for the rest of the session.
                        defer { isRunningSelfCheck = false }
                        selfCheckReport = await online.runSelfCheck()
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isRunningSelfCheck)
            }
            .disabled(!settings.onlineSearchEnabled)
        } header: {
            Text("在线音乐")
        } footer: {
            Text(
                "开启后可在「搜索」页查找在线歌曲。在线歌曲会作为记录加入资料库，"
                    + "不下载音频，播放时实时向音源请求播放地址。"
                    + "音质上限取决于音源接口，目前为 128K。"
            )
        }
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
