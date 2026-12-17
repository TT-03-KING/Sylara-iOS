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
    @AppStorage("sylara.ios.playlistsViewStyle") private var viewStyle: PlaylistViewStyle = .list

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
                Button {
                    viewStyle = viewStyle == .grid ? .list : .grid
                } label: {
                    Image(systemName: viewStyle == .grid ? "list.bullet" : "square.grid.2x2")
                        .foregroundStyle(.primary)
                }
                .tint(.primary)
                .accessibilityLabel("切换歌单显示方式")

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
        .sheet(isPresented: coverPickerBinding) {
            if let playlist = coverPickerPlaylist {
                PlaylistCoverPickerSheet(playlist: playlist)
            }
        }
    }

    private var coverPickerBinding: Binding<Bool> {
        Binding(
            get: { coverPickerPlaylist != nil },
            set: { if !$0 { coverPickerPlaylist = nil } }
        )
    }

    @ViewBuilder
    private var playlistContent: some View {
        switch viewStyle {
        case .list:
            List {
                if online.isEnabled {
                    Section("在线歌单") {
                        ForEach(online.myPlaylists) { playlist in
                            NavigationLink {
                                OnlinePlaylistDetailView(playlist: playlist)
                            } label: {
                                OnlinePlaylistRow(playlist: playlist)
                            }
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                        if !online.recentTracks.isEmpty {
                            NavigationLink {
                                OnlineRecentView()
                            } label: {
                                OnlineRecentRow()
                            }
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                    }
                }

                Section("本地歌单") {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistDetailView(playlist: playlist)
                        } label: {
                            PlaylistRow(playlist: playlist)
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .contextMenu {
                            playlistMenu(playlist)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                playlistToDelete = playlist
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                playlistToRename = playlist
                                renameText = playlist.name
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .animation(Motion.cell, value: playlists.map(\.id))

        case .grid:
            ScrollView {
                if online.isEnabled {
                    VStack(alignment: .leading, spacing: Sp.m) {
                        Text("在线歌单")
                            .font(Ty.sectionTitle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(online.myPlaylists) { playlist in
                            NavigationLink {
                                OnlinePlaylistDetailView(playlist: playlist)
                            } label: {
                                OnlinePlaylistRow(playlist: playlist)
                            }
                        }
                        if !online.recentTracks.isEmpty {
                            NavigationLink {
                                OnlineRecentView()
                            } label: {
                                OnlineRecentRow()
                            }
                        }
                    }
                    .padding(.horizontal, Sp.gutter)
                }

                Text("本地歌单")
                    .font(Ty.sectionTitle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Sp.gutter)
                    .padding(.top, Sp.l)
                LazyVGrid(
                    // 固定三列（adaptive(150) 在手机上只会排两列）。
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
            PlaylistCoverView(playlist: playlist, cornerRadius: 11)
                .frame(width: 60, height: 60)

            VStack(alignment: .leading, spacing: 5) {
                Text(playlist.name)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                // Resolved count, matching the detail header: an item whose song
                // was deleted would otherwise be counted here but not shown there.
                Text("\(playlist.orderedSongs.count) 首歌曲")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                if let cover = playlist.coverSong {
                    Text("\(cover.displayArtist) · \(cover.displayAlbum)")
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
        // Tight row padding. With the separators gone and the cover reduced, this
        // is what sets the rhythm between rows; the previous value left each
        // playlist floating with a wide band above and below it.
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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

private struct OnlinePlaylistRow: View {
    let playlist: NeteasePlaylist

    var body: some View {
        HStack(spacing: 14) {
            RemoteArtwork(url: playlist.coverURL, side: 60)
            VStack(alignment: .leading, spacing: 5) {
                Text(playlist.displayName)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text(playlist.isLikedSongs ? "网易云 · 我喜欢的音乐" : "网易云 · \(playlist.trackCount) 首")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private struct OnlineRecentRow: View {
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 11)
                .fill(Color(uiColor: .secondarySystemFill))
                .frame(width: 60, height: 60)
                .overlay {
                    Image(systemName: "clock")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            VStack(alignment: .leading, spacing: 5) {
                Text("在线最近播放")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                Text("网易云")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

private enum PlaylistViewStyle: String {
    case list
    case grid
}
