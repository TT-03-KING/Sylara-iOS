import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PlaylistsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query(sort: \Playlist.updatedAt, order: .reverse) private var playlists: [Playlist]

    @State private var showsCreatePlaylist = false
    @State private var newPlaylistName = ""
    @State private var playlistToRename: Playlist?
    @State private var renameText = ""
    @State private var playlistToDelete: Playlist?
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var transferError: String?

    var body: some View {
        Group {
            if playlists.isEmpty {
                EmptyStateView(
                    icon: "rectangle.stack.badge.plus",
                    title: "还没有歌单",
                    message: "新建歌单，把不同心情的歌曲放在一起。",
                    actionTitle: "新建歌单",
                    action: { showsCreatePlaylist = true }
                )
            } else {
                List(playlists) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlist: playlist)
                    } label: {
                        PlaylistRow(playlist: playlist)
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .contextMenu {
                        Button {
                            playlistToRename = playlist
                            renameText = playlist.name
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button {
                            export(playlist)
                        } label: {
                            Label("导出这个歌单", systemImage: "square.and.arrow.up")
                        }
                        Divider()
                        Button(role: .destructive) {
                            playlistToDelete = playlist
                        } label: {
                            Label("删除歌单", systemImage: "trash")
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(.ultraThinMaterial)
                .safeAreaPadding(.bottom, player.hasCurrentSong ? 76 : 0)
                .animation(.snappy(duration: 0.24), value: playlists.map(\.id))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "Playlists")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showsCreatePlaylist = true
                    } label: {
                        Label("新建歌单", systemImage: "plus")
                    }
                    Button {
                        exportAll()
                    } label: {
                        Label("导出全部歌单", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        showsImporter = true
                    } label: {
                        Label("合并导入歌单", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("歌单操作")
            }
        }
        .alert("新建歌单", isPresented: $showsCreatePlaylist) {
            TextField("输入歌单名称", text: $newPlaylistName)
            Button("取消", role: .cancel) {
                newPlaylistName = ""
            }
            Button("创建") {
                _ = library.createPlaylist(named: newPlaylistName)
                newPlaylistName = ""
            }
        }
        .alert("重命名歌单", isPresented: renameBinding) {
            TextField("歌单名称", text: $renameText)
            Button("取消", role: .cancel) {
                playlistToRename = nil
            }
            Button("保存") {
                if let playlistToRename {
                    library.renamePlaylist(playlistToRename, to: renameText)
                }
                playlistToRename = nil
            }
        }
        .confirmationDialog(
            "删除歌单“\(playlistToDelete?.name ?? "")”？",
            isPresented: deleteBinding,
            titleVisibility: .visible
        ) {
            Button("删除歌单", role: .destructive) {
                if let playlistToDelete {
                    library.deletePlaylist(playlistToDelete)
                }
                playlistToDelete = nil
            }
            Button("取消", role: .cancel) {
                playlistToDelete = nil
            }
        } message: {
            Text("只会删除歌单，不会删除资料库中的歌曲。")
        }
        .fileExporter(
            isPresented: $showsExporter,
            document: transferDocument,
            contentType: .json,
            defaultFilename: "Sylara-Playlists"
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
            importPlaylists(result)
        }
        .alert("文件操作失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
        }
    }

    private var renameBinding: Binding<Bool> {
        Binding(
            get: { playlistToRename != nil },
            set: { if !$0 { playlistToRename = nil } }
        )
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { playlistToDelete != nil },
            set: { if !$0 { playlistToDelete = nil } }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
    }

    private func exportAll() {
        do {
            transferDocument = TransferDocument(data: try library.exportPlaylists())
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private func export(_ playlist: Playlist) {
        do {
            transferDocument = TransferDocument(data: try library.exportPlaylist(playlist))
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private func importPlaylists(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            library.importPlaylists(from: try Data(contentsOf: url))
        } catch {
            transferError = error.localizedDescription
        }
    }
}

private struct PlaylistRow: View {
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 14) {
            ArtworkView(song: playlist.coverSong, cornerRadius: 13)
                .frame(width: 72, height: 72)

            VStack(alignment: .leading, spacing: 5) {
                Text(playlist.name)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text("\(playlist.items.count) 首歌曲")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                if let first = playlist.coverSong {
                    Text("\(first.displayArtist) · \(first.displayAlbum)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}
