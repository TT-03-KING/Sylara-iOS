import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PlaylistsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(OnlineMusicService.self) private var online
    @Query(sort: \Playlist.updatedAt, order: .reverse) private var playlists: [Playlist]

    @State private var showsCreatePlaylist = false
    @State private var showsCreateOnlinePlaylist = false
    @State private var onlinePlaylistToDelete: NeteasePlaylist?
    @State private var isUpdatingOnlinePlaylists = false
    @State private var newPlaylistName = ""
    @State private var newOnlinePlaylistName = ""
    @State private var playlistToRename: Playlist?
    @State private var renameText = ""
    @State private var playlistToDelete: Playlist?
    @State private var coverPickerPlaylist: Playlist?
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var transferError: String?

    var body: some View {
        Group {
            if playlists.isEmpty, online.myPlaylists.isEmpty, !online.session.isLoggedIn {
                EmptyStateView(
                    icon: "rectangle.stack.badge.plus",
                    title: "还没有歌单",
                    message: "新建歌单，把不同心情的歌曲放在一起。",
                    actionTitle: "新建歌单",
                    action: { showsCreatePlaylist = true }
                )
            } else {
                playlistContent
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "歌单")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showsCreateOnlinePlaylist = true
                    } label: {
                        Label("新建在线歌单", systemImage: "globe")
                    }
                    Button {
                        showsCreatePlaylist = true
                    } label: {
                        Label("新建本地歌单", systemImage: "plus")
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
        .alert(
            "删除歌单“\(playlistToDelete?.name ?? "")”？",
            isPresented: deleteBinding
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
        // A `Bool` + optional pair rather than `.sheet(item:)`: `Playlist` declares
        // its own `id`, and SwiftData's `PersistentModel` supplies `Identifiable`
        // too, so relying on that conformance is ambiguous.
        .task {
            guard online.isEnabled else { return }
            await online.loadHome()
        }
        .alert("新建在线歌单", isPresented: $showsCreateOnlinePlaylist) {
            TextField("输入歌单名称", text: $newOnlinePlaylistName)
            Button("取消", role: .cancel) { newOnlinePlaylistName = "" }
            Button("创建") { createOnlinePlaylist() }
        } message: {
            Text("歌单会建在你的网易云账号里。")
        }
        .alert(
            "删除在线歌单“\(onlinePlaylistToDelete?.displayName ?? "")”？",
            isPresented: onlineDeleteBinding
        ) {
            Button("删除", role: .destructive) {
                if let playlist = onlinePlaylistToDelete {
                    deleteOnlinePlaylist(playlist)
                }
            }
            Button("取消", role: .cancel) { onlinePlaylistToDelete = nil }
        } message: {
            Text("会从网易云账号中删除这个歌单。")
        }
        .sheet(isPresented: coverPickerBinding) {
            if let playlist = coverPickerPlaylist {
                PlaylistCoverPickerSheet(playlist: playlist)
            }
        }
    }

    private let onlinePlaylistColumns = Array(
        repeating: GridItem(.flexible(), spacing: Sp.m),
        count: 3
    )

    /// 在线歌单沿用首页/货架的三列大封面卡片。
    @ViewBuilder
    private var onlinePlaylistCards: some View {
        LazyVGrid(columns: onlinePlaylistColumns, spacing: Sp.l) {
            ForEach(online.myPlaylists) { playlist in
                NavigationLink {
                    OnlinePlaylistDetailView(playlist: playlist)
                } label: {
                    OnlineGridCard(
                        artworkURL: playlist.coverURL,
                        title: playlist.displayName
                    )
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if playlist.isOwned, !playlist.isLikedSongs {
                        Button(role: .destructive) {
                            onlinePlaylistToDelete = playlist
                        } label: {
                            Label("删除在线歌单", systemImage: "trash")
                        }
                    } else if !playlist.isOwned, !playlist.isLikedSongs {
                        Button(role: .destructive) {
                            unsubscribeOnlinePlaylist(playlist)
                        } label: {
                            Label("取消收藏", systemImage: "bookmark.slash")
                        }
                    }
                }
            }
            if !online.recentTracks.isEmpty {
                NavigationLink {
                    OnlineRecentView()
                } label: {
                    OnlineGridCard(
                        artworkURL: online.recentTracks.first?.artworkURL,
                        title: "最近播放"
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Sp.gutter)
    }

    private var coverPickerBinding: Binding<Bool> {
        Binding(
            get: { coverPickerPlaylist != nil },
            set: { if !$0 { coverPickerPlaylist = nil } }
        )
    }

    @ViewBuilder
    private var playlistContent: some View {
        ScrollView {
            if online.isEnabled {
                VStack(alignment: .leading, spacing: Sp.m) {
                    Text("在线歌单")
                        .font(Ty.sectionTitle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Sp.gutter)
                    onlinePlaylistCards
                }
            }

            Text("本地歌单")
                .font(Ty.sectionTitle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Sp.gutter)
                .padding(.top, Sp.l)
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: Sp.m),
                    GridItem(.flexible(), spacing: Sp.m),
                    GridItem(.flexible(), spacing: Sp.m)
                ],
                spacing: 16
            ) {
                ForEach(playlists) { playlist in
                    NavigationLink {
                        PlaylistDetailView(playlist: playlist)
                    } label: {
                        PlaylistGridCell(playlist: playlist)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        playlistMenu(playlist)
                    }
                }
            }
            .padding(Sp.gutter)
        }
        .pageBackdrop()
        .animation(Motion.cell, value: playlists.map(\.id))
    }

    @ViewBuilder
    private func playlistMenu(_ playlist: Playlist) -> some View {
        Button {
            playlistToRename = playlist
            renameText = playlist.name
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            coverPickerPlaylist = playlist
        } label: {
            Label("选择封面", systemImage: "photo.on.rectangle")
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

    private var onlineDeleteBinding: Binding<Bool> {
        Binding(
            get: { onlinePlaylistToDelete != nil },
            set: { if !$0 { onlinePlaylistToDelete = nil } }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
    }

    private func createOnlinePlaylist() {
        let name = newOnlinePlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        newOnlinePlaylistName = ""
        Task { @MainActor in
            do {
                let created = try await online.createPlaylist(named: name)
                library.notify("已新建在线歌单《\(created.displayName)》")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "新建在线歌单失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func unsubscribeOnlinePlaylist(_ playlist: NeteasePlaylist) {
        guard !isUpdatingOnlinePlaylists else { return }
        isUpdatingOnlinePlaylists = true
        Task { @MainActor in
            defer { isUpdatingOnlinePlaylists = false }
            do {
                try await online.unsubscribePlaylist(playlist)
                library.notify("已取消收藏《\(playlist.displayName)》")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "取消收藏失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func deleteOnlinePlaylist(_ playlist: NeteasePlaylist) {
        guard !isUpdatingOnlinePlaylists else { return }
        isUpdatingOnlinePlaylists = true
        Task { @MainActor in
            defer { isUpdatingOnlinePlaylists = false }
            do {
                try await online.deletePlaylist(playlist)
                library.notify("已删除在线歌单《\(playlist.displayName)》")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "删除在线歌单失败",
                    message: error.localizedDescription
                )
            }
        }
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

private struct PlaylistGridCell: View {
    let playlist: Playlist

    var body: some View {
        VStack(spacing: 8) {
            PlaylistCoverView(playlist: playlist, cornerRadius: 14)

            Text(playlist.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .multilineTextAlignment(.center)
            Text("\(playlist.items.count) 首歌曲")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

