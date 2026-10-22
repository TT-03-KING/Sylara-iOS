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
    @State private var coverPickerPlaylist: Playlist?
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var transferError: String?
    /// Colour sampled from the first playlist's cover, used for the soft wash at
    /// the top of the page. `nil` until it resolves, which simply means no wash.
    @State private var headerTint: Color?
    @AppStorage("sylara.ios.playlistsViewStyle") private var viewStyle: PlaylistViewStyle = .list

    var body: some View {
        Group {
            if playlists.isEmpty {
                // The empty state had no background of its own, so it fell back to
                // the system default while the populated list is grouped grey —
                // the page changed colour as soon as the first playlist existed.
                EmptyStateView(
                    icon: "rectangle.stack.badge.plus",
                    title: "还没有歌单",
                    message: "新建歌单，把不同心情的歌曲放在一起。",
                    actionTitle: "新建歌单",
                    action: { showsCreatePlaylist = true }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                playlistContent
            }
        }
        // A wash of the first cover's colour behind the top of the list, fading
        // out downwards.
        //
        // `background`, not `overlay`: as an overlay it painted *on top of* the
        // rows and tinted the covers themselves. Behind them it only colours the
        // surface, which is the intent. It is still one colour underneath, so the
        // horizontal seam the unified background removed does not come back.
        .background(alignment: .top) {
            if let headerTint {
                LinearGradient(
                    colors: [headerTint.opacity(0.22), headerTint.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 240)
                .allowsHitTesting(false)
                .ignoresSafeArea()
            }
        }
        // Re-samples when the first playlist's cover changes, not only when a
        // different playlist becomes first: adding a song or picking a cover
        // changes the colour while the playlist id stays the same.
        .task(id: headerTintKey) {
            await loadHeaderTint()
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
            List(playlists) { playlist in
                NavigationLink {
                    PlaylistDetailView(playlist: playlist)
                } label: {
                    PlaylistRow(playlist: playlist)
                }
                // No separators: each row already carries a 72pt cover and plenty
                // of padding, so a hairline adds nothing. It also ran from the
                // screen edge while the row content is inset by the gutter, which
                // made it read as a misaligned table rule rather than a divider.
                .listRowSeparator(.hidden)
                // `.listRowBackground(Color.clear)` is what actually unifies the
                // page. `.scrollContentBackground(.hidden)` below only clears the
                // scroll view's own backdrop; every row still painted an opaque
                // `.systemBackground`, so the list stayed white while the area
                // past the last row showed the grouped colour — the hard
                // horizontal step this was meant to remove.
                .listRowBackground(Color.clear)
                .contextMenu {
                    playlistMenu(playlist)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemGroupedBackground))
            .animation(Motion.cell, value: playlists.map(\.id))

        case .grid:
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: 15)],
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
            .background(Color(uiColor: .systemGroupedBackground))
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

    /// Identity for the header tint: the first playlist and the cover it resolves
    /// to. Keying on the playlist id alone missed the common case of adding a song
    /// to the playlist that happens to be first, which changes its cover without
    /// changing its id.
    private var headerTintKey: String {
        guard let playlist = playlists.first else { return "none" }
        let coverID = playlist.coverSong?.id.uuidString ?? "no-cover"
        return "\(playlist.id.uuidString)-\(coverID)"
    }

    /// Samples the first cover's dominant colour for the header wash.
    ///
    /// The first playlist is the anchor: the list is ordered, so the top row is
    /// the one the eye lands on first. Sampling every row would turn the page into
    /// a patchwork and make the colour jump on every scroll.
    private func loadHeaderTint() async {
        guard let cover = playlists.first?.coverSong else {
            headerTint = nil
            return
        }
        let sampled = await ArtworkImageCache.shared.colorAsync(for: cover)
        guard !Task.isCancelled else { return }
        headerTint = sampled.map(Color.init(uiColor:))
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
        // More generous than before: with the separators gone, this padding is
        // the only thing separating one playlist from the next.
        .padding(.vertical, Sp.s + 2)
        .contentShape(Rectangle())
    }
}

private struct PlaylistGridCell: View {
    let playlist: Playlist

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ArtworkView(song: playlist.coverSong, cornerRadius: 14)

            Text(playlist.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
            Text("\(playlist.items.count) 首歌曲")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

private enum PlaylistViewStyle: String {
    case list
    case grid
}
