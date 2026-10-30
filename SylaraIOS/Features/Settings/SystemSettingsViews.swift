import SwiftUI
import UniformTypeIdentifiers

/// Settings backup, logs and the system-library sync.
///
/// Import/export used to sit in one section of the main list with three identical
/// look-alike buttons and no explanation of what each file was. Grouped by what
/// the user is trying to do, each one says what it carries.
struct DataBackupView: View {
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
            Section("设置备份") {
                Button {
                    exportSettings()
                } label: {
                    Label("导出设置", systemImage: "square.and.arrow.up")
                }

                Button {
                    showsImporter = true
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
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                }
                Text("只导入新增歌曲、更新变化内容，并移除已经删除的系统歌曲。导入本地文件请用资料库页的导入按钮。")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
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

/// Media library sync, kept out of the main list.
struct MediaLibrarySyncView: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        Form {
            Section {
                Button {
                    Task {
                        await library.syncSystemMediaLibrary()
                    }
                } label: {
                    // A running sync cannot be started again (the store ignores a
                    // second call), so the button shows that instead of looking
                    // tappable while nothing happens.
                    if library.isSyncingMediaLibrary {
                        Label("正在同步…", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.secondary)
                    } else {
                        Label("同步系统媒体库", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(library.isSyncingMediaLibrary)
            } header: {
                Text("同步")
            } footer: {
                Text("只导入新增歌曲、更新变化内容，并移除已经删除的系统歌曲。受版权保护的歌曲可能只能以引用形式出现。")
            }
        }
        .navigationTitle("媒体库同步")
        .navigationBarTitleDisplayMode(.inline)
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
