import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player

    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var exportFilename = "Sylara-Settings"
    @State private var exportContentType: UTType = .json
    @State private var showsImporter = false
    @State private var transferError: String?

    var body: some View {
        Form {
            appearanceSection(settings: settings)
            playbackSection(settings: settings)
            playerLayoutSection(settings: settings)
            lyricsSection(settings: settings)
            layoutSection(settings: settings)
            launchSection(settings: settings)
            librarySyncSection
            dataSection
            aboutSection
        }
        .scrollContentBackground(.hidden)
        // A material background behind a scrolling `Form` re-samples its blur on
        // every frame; the grouped background is static and matches the system
        // settings look.
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "设置")
            }
        }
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
        .fileImporter(
            isPresented: $showsImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importSettings(result)
        }
        .alert("导入导出失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
        }
        .overlay {
            if let progress = library.importProgress {
                ImportProgressOverlay(progress: progress)
            }
        }
    }

    private func appearanceSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("外观") {
            Picker("主题", selection: $settings.appearance) {
                ForEach(AppAppearance.allCases) { appearance in
                    Label(appearance.title, systemImage: appearance.icon).tag(appearance)
                }
            }
            .pickerStyle(.inline)

            if settings.appearance == .followArtwork {
                Text("以当前播放歌曲的模糊封面作为背景，上下用封面取色衔接。")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }

            if settings.supportsLockScreenFullScreenEffect {
                Toggle("锁屏全屏特效", isOn: $settings.lockScreenFullScreenEffect)
                    .onChange(of: settings.lockScreenFullScreenEffect) { _, _ in
                        player.refreshNowPlaying()
                    }
                Text("需要 iOS 26 或更高版本。用当前封面作为锁屏全屏背景。")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("封面密度", selection: $settings.gridDensity) {
                ForEach(GridDensity.allCases) { density in
                    Text(density.title).tag(density)
                }
            }

            VStack(alignment: .leading) {
                HStack {
                    Text("封面圆角")
                    Spacer()
                    Text("\(Int(settings.artworkCornerRadius))")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.artworkCornerRadius, in: 0...28, step: 1)
            }
        }
    }

    private func playbackSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("播放") {
            Picker("默认播放模式", selection: $settings.defaultPlaybackMode) {
                ForEach(PlaybackMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .onChange(of: settings.defaultPlaybackMode) { _, newValue in
                player.playbackMode = newValue
            }

            // The three modes were indistinguishable by name alone, so each one
            // carries a one-line explanation.
            Text(settings.defaultPlaybackMode.detail)
                .font(Ty.caption)
                .foregroundStyle(.secondary)

            Toggle(
                "单曲循环",
                isOn: Binding(
                    get: { player.repeatMode == .one },
                    set: { enabled in
                        player.repeatMode = enabled ? .one : .off
                    }
                )
            )

            LabeledContent("当前队列") {
                Text(player.queueTitle)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func launchSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("启动") {
            VStack(alignment: .leading) {
                HStack {
                    Text("开屏动画")
                    Spacer()
                    Text(String(format: "%.1f 秒", settings.launchAnimationDuration))
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: $settings.launchAnimationDuration,
                    in: 0.5...4,
                    step: 0.1
                )
            }
            Toggle("显示开屏进度条", isOn: $settings.showLaunchProgress)
        }
    }

    private func lyricsSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("歌词") {
            Toggle("显示翻译", isOn: $settings.showTranslation)

            VStack(alignment: .leading) {
                HStack {
                    Text("歌词大小")
                    Spacer()
                    Text("\(Int(settings.lyricsFontSize))")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.lyricsFontSize, in: 18...48, step: 1)
            }

            weightPicker(
                title: "歌词字重",
                selection: settings.lyricsFontWeight,
                apply: { settings.lyricsFontWeight = $0 }
            )

            VStack(alignment: .leading) {
                HStack {
                    Text("译文大小")
                    Spacer()
                    Text("\(Int(settings.translationFontSize))")
                        .foregroundStyle(.secondary)
                }
                Slider(value: $settings.translationFontSize, in: 12...30, step: 1)
            }

            weightPicker(
                title: "译文字重",
                selection: settings.translationFontWeight,
                apply: { settings.translationFontWeight = $0 }
            )
        }
    }

    private func layoutSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("资料库") {
            Picker("默认排序", selection: $settings.librarySort) {
                ForEach(LibrarySort.allCases) { sort in
                    Label(sort.title, systemImage: sort.icon).tag(sort)
                }
            }
        }
    }

    private var dataSection: some View {
        Section("数据") {
            Button {
                exportSettings()
            } label: {
                Label("导出设置", systemImage: "square.and.arrow.up")
            }

            Button {
                exportLogs()
            } label: {
                Label("导出日志", systemImage: "doc.text.magnifyingglass")
            }

            Button {
                showsImporter = true
            } label: {
                Label("导入设置", systemImage: "square.and.arrow.down")
            }
        }
    }

    private var aboutSection: some View {
        Section("关于") {
            LabeledContent("应用", value: "Sylara")
            LabeledContent("版本", value: appVersion)
            Text("iOS 原生版本聚焦本地音乐库、歌词、收藏与歌单；不包含桌面歌词和全局快捷键。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func weightPicker(
        title: String,
        selection: Int,
        apply: @escaping (Int) -> Void
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: Binding(
                get: { selection },
                set: apply
            )) {
                ForEach([300, 400, 500, 600, 700, 800, 900, 1000], id: \.self) { weight in
                    Text("\(weight)").tag(weight)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private func exportSettings() {
        do {
            transferDocument = TransferDocument(data: try library.exportSettings(settings))
            exportFilename = "Sylara-Settings"
            exportContentType = .json
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private var librarySyncSection: some View {
        Section("媒体库同步") {
            Button {
                Task {
                    await library.syncSystemMediaLibrary()
                }
            } label: {
                Label("同步系统媒体库", systemImage: "arrow.triangle.2.circlepath")
            }
            Text("只导入新增歌曲、更新变化内容，并移除已经删除的系统歌曲。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func playerLayoutSection(settings model: AppSettings) -> some View {
        @Bindable var settings = model

        return Section("播放器布局") {
            layoutSlider(
                title: "底部区域间距",
                value: $settings.playerBottomSpacing,
                range: 12...44,
                suffix: "pt"
            )
            layoutSlider(
                title: "迷你播放器边距",
                value: $settings.miniPlayerHorizontalInset,
                range: 0...24,
                suffix: "pt"
            )
            ColorPicker(
                "播放文字颜色",
                selection: Binding(
                    get: { settings.playerTextColor },
                    set: { settings.setPlayerTextColor($0) }
                ),
                supportsOpacity: false
            )
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("播放文字粗细")
                    Spacer()
                    Text("\(settings.playerTextWeight)")
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(settings.playerTextWeight) },
                        set: { settings.playerTextWeight = Int($0) }
                    ),
                    in: 300...900,
                    step: 100
                )
            }
        }
    }

    private func layoutSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        suffix: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue.rounded())) \(suffix)")
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 1)
        }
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

    private func importSettings(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            library.importSettings(from: try Data(contentsOf: url), settings: settings)
            player.playbackMode = settings.defaultPlaybackMode
        } catch {
            transferError = error.localizedDescription
        }
    }
}
