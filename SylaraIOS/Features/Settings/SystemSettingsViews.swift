import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Collection and settings backup, logs, the system-library sync, and reset.
///
/// Import/export used to sit in one section of the main list with three identical
/// look-alike buttons and no explanation of what each file was. Grouped by what
/// the user is trying to do, each one says what it carries.
/// What the shared document picker is currently importing.
private enum ImportKind {
    case settings
    case collections
}

struct DataBackupView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(LyricsService.self) private var lyricsService
    @Environment(OnlineMusicService.self) private var online

    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var exportFilename = "Sylara-Settings"
    @State private var exportContentType: UTType = .json
    /// One picker for both imports.
    ///
    /// Two `.fileImporter` modifiers on the same view do not coexist: SwiftUI
    /// keeps a single document-picker presentation per view, so the second
    /// replaced the first and one of the two buttons did nothing at all — which
    /// button varied by iOS version, which is why it only broke on some devices.
    @State private var showsFileImporter = false
    @State private var importKind: ImportKind = .settings
    @State private var transferError: String?
    @State private var showsClearConfirmation = false
    @State private var isClearing = false
    /// 设置导出包含网易云登录凭证时的确认弹窗
    @State private var showsCookieWarning = false
    /// 清空日志的二次确认
    @State private var showsLogClearConfirmation = false
    /// Size of the on-disk cover cache, read off the main thread.
    @State private var coverCacheBytes: Int64?
    @State private var localSync = LocalSyncService()
    @State private var isRunningSelfCheck = false
    @State private var selfCheckReport: String?

    // MARK: - 小节

    // body 拆小：iCloud 与在线音乐并入本页后，整个 Form 曾大到编译器无法在
    // 合理时间内完成类型检查，每个小节单独成属性，body 只做拼装。
    private var syncSection: some View {
        @Bindable var settings = settings

        return Section {
            SettingsRow(
                title: "本机名称",
                detail: "附近设备列表里显示的名字"
            ) {
                TextField(LocalSyncService.defaultDeviceName, text: $settings.deviceName)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
            }
            .pageRow()

            switch localSync.phase {
            case .idle:
                Button {
                    beginSyncBrowsing()
                } label: {
                    Label("查找附近设备", systemImage: "antenna.radiowaves.left.and.right")
                }

            case .browsing:
                if localSync.peers.isEmpty {
                    HStack(spacing: Sp.xs) {
                        ProgressView()
                        Text("正在搜索附近的设备…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(localSync.peers) { peer in
                        Button {
                            localSync.sync(with: peer)
                        } label: {
                            HStack(spacing: Sp.s) {
                                Label(peer.name, systemImage: "iphone")
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 0)
                                Text("同步")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
                Button("停止搜索", role: .cancel) {
                    localSync.stop()
                }

            case .exchanging(let name):
                HStack(spacing: Sp.xs) {
                    ProgressView()
                    Text("正在与「\(name)」同步…")
                        .foregroundStyle(.secondary)
                }

            case .finished:
                Label("已同步，歌单与喜爱已合并", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                Button {
                    beginSyncBrowsing()
                } label: {
                    Label("再次查找", systemImage: "arrow.triangle.2.circlepath")
                }

            case .failed(let reason):
                Text(reason)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
                Button {
                    beginSyncBrowsing()
                } label: {
                    Label("重新查找", systemImage: "arrow.triangle.2.circlepath")
                }
            }
        } header: {
            Text("同步")
        }
    }

    private var onlineSection: some View {
        @Bindable var settings = settings
        return Section("在线音乐") {
                    NavigationLink {
                        OnlineAccountsView()
                    } label: {
                        SettingsLinkRow(
                            title: "账号与权益",
                            summary: accountSummary
                        )
                    }
                    .pageRow()

                    SettingsRow(title: "音源地址") {
                        TextField("https://music.163.com", text: $settings.onlineAPIBaseURL)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }

                    if let issue = online.configurationIssue {
                        Text(issue)
                            .font(Ty.caption)
                            .foregroundStyle(.red)
                    }

                    SettingsRow(title: "连接自检") {
                        Button(isRunningSelfCheck ? "检查中…" : "开始") {
                            isRunningSelfCheck = true
                            Task { @MainActor in
                                defer { isRunningSelfCheck = false }
                                selfCheckReport = await online.runSelfCheck()
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isRunningSelfCheck)
                    }
                }
    }

    var body: some View {
        Form {
            // Carries the translucent row surface down to every section while a
            // page background is on; a no-op otherwise.
            Group {
                syncSection

                onlineSection

                Section {
                    Button {
                        exportCollections()
                    } label: {
                        Label("导出所有歌单与喜爱", systemImage: "square.and.arrow.up")
                    }
                    .pageRow()

                    Button {
                        importKind = .collections
                        showsFileImporter = true
                    } label: {
                        Label("导入所有歌单与喜爱", systemImage: "square.and.arrow.down")
                    }
                    .pageRow()
                } header: {
                    Text("歌单与喜爱")
                }

                Section {
                    Button {
                        // 设置备份会带走网易云登录凭证（Cookie），有账号时先警示
                        if online.session.accounts.isEmpty {
                            exportSettings()
                        } else {
                            showsCookieWarning = true
                        }
                    } label: {
                        Label("导出设置", systemImage: "square.and.arrow.up")
                    }
                    .pageRow()

                    Button {
                        importKind = .settings
                        showsFileImporter = true
                    } label: {
                        Label("导入设置", systemImage: "square.and.arrow.down")
                    }
                    .pageRow()
                } header: {
                    Text("设置备份")
                }

                Section {
                    SettingsRow(
                        title: "封面缓存",
                        detail: coverCacheBytes.map(Self.formatted) ?? "正在统计…"
                    ) {
                        Button("清理") {
                            Task { @MainActor in
                                await CoverDiskCache.clear()
                                coverCacheBytes = await CoverDiskCache.totalBytes()
                                ArtworkImageCache.shared.removeAll()
                                library.notify("封面缓存已清理")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled((coverCacheBytes ?? 0) == 0)
                    }
                    .pageRow()
                } header: {
                    Text("缓存")
                } footer: {
                    Text("在线歌曲的封面会缓存到本机，上限 5 GB，超出后自动清理最久未使用的。")
                        .font(Ty.caption)
                }

                Section("诊断") {
                    Button {
                        exportLogs()
                    } label: {
                        Label("导出日志", systemImage: "doc.text.magnifyingglass")
                    }
                    .pageRow()

                    Button(role: .destructive) {
                        showsLogClearConfirmation = true
                    } label: {
                        Label("清空日志", systemImage: "trash")
                    }
                    .pageRow()
                }

                Section("系统媒体库") {
                    Button {
                        Task {
                            await library.syncSystemMediaLibrary()
                        }
                    } label: {
                        // One sync at a time, and the button says so instead of
                        // appearing tappable while the store silently ignores it.
                        if library.isSyncingMediaLibrary {
                            Label("正在同步…", systemImage: "arrow.triangle.2.circlepath")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(library.isSyncingMediaLibrary)
                    .pageRow()
                    if library.isSyncingMediaLibrary,
                       let progress = library.importProgress {
                        LibrarySyncStatusRow(progress: progress)
                            .pageRow()
                    }
                    Text("只导入新增歌曲、更新变化内容，并移除已经删除的系统歌曲。导入本地文件请用资料库页的导入按钮。")
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                        .pageRow()
                }

                Section {
                    Button(role: .destructive) {
                        showsClearConfirmation = true
                    } label: {
                        if isClearing {
                            Label("正在清除…", systemImage: "trash")
                        } else {
                            Label("清除所有数据", systemImage: "trash")
                        }
                    }
                    .disabled(isClearing)
                    .pageRow()
                } header: {
                    Text("重置")
                } footer: {
                    Text("删除全部歌曲、导入的音频、歌单、喜爱、播放状态、歌词、封面缓存和设置。系统音乐库中的原文件不会被删除。")
                        .font(Ty.caption)
                }
            }
            .pageRow()
        }
        .pageSurface()
        .alert("清空日志？", isPresented: $showsLogClearConfirmation) {
            Button("清空", role: .destructive) {
                AppLog.clearAll()
                AppLog.log("日志已清空")
                library.notify("日志已清空")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除当前日志和上一次的日志备份。之后的导出只会包含清空之后的内容。")
        }
        .alert("导出包含账号凭证", isPresented: $showsCookieWarning) {
            Button("仍要导出", role: .destructive) { exportSettings() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("设置文件会包含网易云账号的登录凭证（Cookie），拿到这个文件的任何人都可以直接登录你的账号。请勿通过聊天软件、网盘等公开渠道传输。")
        }
        .task {
            coverCacheBytes = await CoverDiskCache.totalBytes()
        }
        .navigationTitle("数据与备份")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $showsExporter,
            document: transferDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            if case let .failure(error) = result {
                transferError = error.localizedDescription
            }
        }
        // One picker, two meanings. `allowedContentTypes` includes plain text and
        // generic data as well as JSON: a backup that has been through a chat app
        // or iCloud Drive can lose its `.json` type, and the picker then greys it
        // out — which reads as "the button does nothing" because nothing at all
        // happens after tapping the file.
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.json, .plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            switch importKind {
            case .settings:
                importSettings(result)
            case .collections:
                importCollections(result)
            }
        }
        .alert("导入导出失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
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
        .confirmationDialog(
            "清除所有数据？",
            isPresented: $showsClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清除所有数据", role: .destructive) {
                Task { await clearAllData() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除所有歌曲、导入的音频、歌单、喜爱、播放状态、歌词、封面缓存和设置。此操作不可撤销，建议先导出所有歌单与喜爱。系统音乐库中的原文件不会被删除。")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
    }

    /// 局域网同步：导出本机快照交给服务，进入「搜索附近设备」状态。选中某台设备
    /// 后才开始交换；对方快照回来时走与「导入歌单与喜爱」相同的合并路径。
    private func beginSyncBrowsing() {
        guard !localSync.isBrowsing else { return }
        do {
            let snapshot = try library.exportLibraryCollections()
            localSync.startBrowsing(snapshot: snapshot, deviceName: settings.deviceName) { incoming in
                library.importLibraryCollections(from: incoming)
                library.notify("已与附近设备同步")
            }
        } catch {
            library.errorPresentation = AppErrorPresentation(
                title: "同步失败",
                message: error.localizedDescription
            )
        }
    }

    private var accountSummary: String {
        guard let content = online.session.contentAccount else {
            return online.session.isLoggedIn ? "已登录" : "未登录"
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

    private func exportSettings() {
        do {
            transferDocument = TransferDocument(
                data: try library.exportSettings(
                    settings,
                    // Every account travels: the backup is meant to restore the
                    // whole setup, and "browse with this one, stream with that
                    // one" is part of it. The screen above says the file will
                    // carry the logins.
                    accounts: online.session.portableAccounts()
                )
            )
            exportFilename = "Sylara-Settings"
            exportContentType = .json
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private func exportCollections() {
        do {
            transferDocument = TransferDocument(
                data: try library.exportLibraryCollections()
            )
            exportFilename = "Sylara-Collections"
            exportContentType = .json
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private static func formatted(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func exportLogs() {
        do {
            transferDocument = TransferDocument(data: try AppLog.exportData())
            exportFilename = "Sylara-Logs"
            exportContentType = .plainText
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    /// Reports a picker failure, except a cancellation.
    ///
    /// The old code returned silently for every non-success, so a real problem —
    /// an unreadable file, a failed download from iCloud Drive — looked exactly
    /// like the button being dead.
    private func reportPickerFailure(_ result: Result<[URL], Error>) {
        guard case let .failure(error) = result else { return }
        let nsError = error as NSError
        guard !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
        else { return }
        transferError = error.localizedDescription
    }

    private func importSettings(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else {
            reportPickerFailure(result)
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            library.importSettings(from: try Data(contentsOf: url), settings: settings) { accounts in
                // Asynchronous: each cookie has to be resolved to a profile
                // before it can become an account, and a file from another
                // device may carry one that has already expired — a dead
                // account is skipped instead of failing the whole import.
                Task { @MainActor in
                    await online.adoptImportedAccounts(accounts)
                }
            }
            player.playbackMode = settings.defaultPlaybackMode
        } catch {
            transferError = error.localizedDescription
        }
    }

    private func importCollections(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else {
            reportPickerFailure(result)
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            library.importLibraryCollections(from: try Data(contentsOf: url))
        } catch {
            transferError = error.localizedDescription
        }
    }

    /// Returns the app to a fresh-install state without deleting any system
    /// music: the player lets go of its songs first, the library drops its rows
    /// and imported copies, then the sandbox caches and defaults are cleared.
    @MainActor
    private func clearAllData() async {
        isClearing = true
        defer { isClearing = false }

        player.resetAfterDataClear()
        library.clearAllLibraryContent()
        lyricsService.invalidate()
        ArtworkImageCache.shared.removeAll()
        await CoverDiskCache.clear()
        await AnimatedArtworkService.shared.clearCache()
        AppLog.clearAll()

        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        settings.resetToDefaults()
        player.playbackMode = settings.defaultPlaybackMode
        player.repeatMode = .off

        // Everything under Sylara/ is app-owned: imported audio, lyrics, logs and
        // generated cover videos. Recreating it leaves the same empty layout as a
        // first launch.
        try? FileManager.default.removeItem(at: AppDirectories.applicationSupport)
        try? AppDirectories.prepare()

        library.clearNotices()
        library.notify("已清除所有数据，建议重新打开 App")
    }
}

/// The whole sync state in one quiet row, right under the button that
/// started it. The old overlay sat on the Settings home screen, so starting
/// a sync from this submenu showed no feedback at all while it ran.
private struct LibrarySyncStatusRow: View {
    let progress: ImportProgress

    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: Sp.s - 2) {
            HStack(spacing: Sp.s) {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .opacity(pulse ? 0.35 : 1)
                    .animation(
                        .easeInOut(duration: 1.1).repeatForever(autoreverses: true),
                        value: pulse
                    )

                Text(progress.title)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: Sp.s)

                if progress.total > 1 {
                    Text("\(progress.completed)/\(progress.total)")
                        .font(Ty.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("\(Int((progress.fraction * 100).rounded()))%")
                        .font(Ty.caption.weight(.semibold).monospacedDigit())
                        .frame(minWidth: 34, alignment: .trailing)
                }
            }

            if progress.total > 1 {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.10))
                        Capsule()
                            .fill(Color.primary.opacity(0.55))
                            .frame(width: geometry.size.width * progress.fraction)
                    }
                }
                .frame(height: 3)
                .animation(.easeOut(duration: 0.25), value: progress.fraction)
            }
        }
        .padding(.vertical, Sp.xxs)
        .transition(.opacity)
        .onAppear { pulse = true }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(progress.title) \(progress.completed) / \(progress.total)")
    }
}

/// Version, what the app is, and the one limitation worth stating up front.
struct AboutView: View {
    var body: some View {
        Form {
            Group {
                Section {
                    HStack(spacing: Sp.l) {
                        appLogo
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sylara")
                                .font(.title3.weight(.bold))
                            Text("版本 \(SettingsView.appVersion)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, Sp.xs)
                    .pageRow()
                }

                Section("本地") {
                    bullet("导入本地音频、同步系统媒体库，自动读取封面与内嵌歌词")
                    bullet("逐字歌词、翻译对照、卡拉 OK 高亮，可手动微调偏移")
                    bullet("五种播放方式：顺序、真随机、固定随机、列表循环、单曲循环")
                    bullet("收藏与自定义歌单，可整体导入导出")
                }

                Section("在线") {
                    bullet("在线搜索与流式播放，不占用设备存储")
                    bullet("登录后可看每日推荐、我的歌单与最近播放，音质最高 320K")
                    bullet("在线歌单可增删歌曲，歌词自动缓存到本地")
                }

                Section("作者") {
                    SettingsRow(title: "作者", text: "TT")
                    if let mail = URL(string: "mailto:1804211671@qq.com") {
                        Link(destination: mail) {
                            SettingsRow(title: "联系邮箱", text: "1804211671@qq.com")
                        }
                        .pageRow()
                    }
                    if let gitHub = URL(string: "https://github.com/TT-03-KING") {
                        Link(destination: gitHub) {
                            SettingsLinkRow(title: "GitHub", summary: "github.com/TT-03-KING")
                        }
                        .pageRow()
                    }
                }

                Section("环境") {
                    SettingsRow(title: "系统要求", text: "iOS 17 或更高版本")
                    SettingsRow(title: "锁屏全屏特效", text: "iOS 26 或更高版本")
                }
            }
            .pageRow()
        }
        .pageSurface()
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Sp.s) {
            Text("·")
            Text(text)
        }
        .font(Ty.caption)
        .foregroundStyle(.secondary)
        .pageRow()
    }

    /// The app's own icon.
    ///
    /// Resolved through `CFBundleIcons` rather than `UIImage(named: "AppIcon")`:
    /// the named lookup is undocumented for icon sets and returns nil on some
    /// builds, while the bundle's icon files are always there.
    private var appLogo: some View {
        Group {
            if let icon = Self.appIcon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.accentColor.opacity(0.14)
                    Image(systemName: "music.note")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    private static var appIcon: UIImage? {
        if let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String],
           let name = files.last,
           let image = UIImage(named: name) {
            return image
        }
        return UIImage(named: "AppIcon")
    }
}
