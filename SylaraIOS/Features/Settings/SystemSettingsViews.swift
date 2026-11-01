import SwiftUI
import UniformTypeIdentifiers

/// Collection and settings backup, logs, the system-library sync, and reset.
///
/// Import/export used to sit in one section of the main list with three identical
/// look-alike buttons and no explanation of what each file was. Grouped by what
/// the user is trying to do, each one says what it carries.
struct DataBackupView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(LyricsService.self) private var lyricsService

    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var exportFilename = "Sylara-Settings"
    @State private var exportContentType: UTType = .json
    @State private var showsSettingsImporter = false
    @State private var showsCollectionsImporter = false
    @State private var transferError: String?
    @State private var showsClearConfirmation = false
    @State private var isClearing = false

    var body: some View {
        Form {
            Section {
                Button {
                    exportCollections()
                } label: {
                    Label("导出所有歌单与喜爱", systemImage: "square.and.arrow.up")
                }

                Button {
                    showsCollectionsImporter = true
                } label: {
                    Label("导入所有歌单与喜爱", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("歌单与喜爱")
            } footer: {
                Text("一个文件包含全部歌单和喜爱的歌曲。导入时按歌曲信息匹配当前资料库，找不到的歌曲会跳过；同名歌单会合并，不会覆盖。")
                    .font(Ty.caption)
            }

            Section("设置备份") {
                Button {
                    exportSettings()
                } label: {
                    Label("导出设置", systemImage: "square.and.arrow.up")
                }

                Button {
                    showsSettingsImporter = true
                } label: {
                    Label("导入设置", systemImage: "square.and.arrow.down")
                }
            }

            Section("诊断") {
                Button {
                    exportLogs()
                } label: {
                    Label("导出日志", systemImage: "doc.text.magnifyingglass")
                }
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
                if library.isSyncingMediaLibrary,
                   let progress = library.importProgress {
                    LibrarySyncStatusRow(progress: progress)
                }
                Text("只导入新增歌曲、更新变化内容，并移除已经删除的系统歌曲。导入本地文件请用资料库页的导入按钮。")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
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
            } header: {
                Text("重置")
            } footer: {
                Text("删除全部歌曲、导入的音频、歌单、喜爱、播放状态、歌词、封面缓存和设置。系统音乐库中的原文件不会被删除。")
                    .font(Ty.caption)
            }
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
        .fileImporter(
            isPresented: $showsSettingsImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importSettings(result)
        }
        .fileImporter(
            isPresented: $showsCollectionsImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importCollections(result)
        }
        .alert("导入导出失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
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

    private func importCollections(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else { return }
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
            Section {
                HStack(spacing: Sp.l) {
                    Image(systemName: "music.note")
                        .font(.system(size: 34, weight: .semibold))
                        .frame(width: 64, height: 64)
                        .background(
                            RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                                .fill(Color.accentColor.opacity(0.14))
                        )
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sylara")
                            .font(.title3.weight(.bold))
                        Text("版本 \(SettingsView.appVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, Sp.xs)
            }

            Section("说明") {
                Text("本地音乐库、歌词、收藏与歌单。所有歌曲与歌词文件都保存在设备上，不会上传。")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }

            Section("环境") {
                SettingsRow(title: "系统要求", text: "iOS 17 或更高版本")
                SettingsRow(title: "锁屏全屏特效", text: "iOS 26 或更高版本")
            }
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}
