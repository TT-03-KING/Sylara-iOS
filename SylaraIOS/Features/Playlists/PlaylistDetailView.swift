import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PlaylistDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    let playlist: Playlist
    @State private var searchText = ""
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var showsAddSongs = false
    @State private var showsRename = false
    @State private var renameText = ""
    @State private var showsDelete = false
    @State private var playlistPickerSongs: [Song] = []
    @State private var showsPlaylistPicker = false
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var transferError: String?
    @State private var lyricsTarget: Song?
    @State private var showsLyricsImporter = false

    private var songs: [Song] {
        let ordered = playlist.orderedSongs
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ordered
        }
        return ordered.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || $0.artist.localizedCaseInsensitiveContains(searchText)
                || $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedSongs: [Song] {
        playlist.orderedSongs.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if playlist.orderedSongs.isEmpty {
                EmptyStateView(
                    icon: "music.note.badge.plus",
                    title: "请先添加歌曲",
                    message: "点击右上角加号，从资料库中选择歌曲加入这个歌单。",
                    actionTitle: "添加歌曲",
                    action: { showsAddSongs = true }
                )
            } else if songs.isEmpty {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "暂无相关歌曲",
                    message: "换个搜索词试试呢~"
                )
            } else {
                grid
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if !playlist.orderedSongs.isEmpty {
                    Button(isSelecting ? "完成" : "选择") {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs.removeAll()
                        }
                    }
                }
            }

            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    PageTitle(title: playlist.name)
                    Text("\(playlist.items.count) 首")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    guard let first = playlist.orderedSongs.first else { return }
                    player.play(
                        song: first,
                        in: playlist.orderedSongs,
                        title: playlist.name
                    )
                } label: {
                    Image(systemName: "play.fill")
                }
                .disabled(playlist.orderedSongs.isEmpty)
                .accessibilityLabel("播放全部")

                Menu {
                    Button {
                        showsAddSongs = true
                    } label: {
                        Label("添加歌曲", systemImage: "plus")
                    }
                    Button {
                        renameText = playlist.name
                        showsRename = true
                    } label: {
                        Label("重命名歌单", systemImage: "pencil")
                    }
                    Button {
                        exportPlaylist()
                    } label: {
                        Label("导出歌单", systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button(role: .destructive) {
                        showsDelete = true
                    } label: {
                        Label("删除歌单", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .searchable(text: $searchText, prompt: "在歌单中搜索")
        .dismissesKeyboardOnInteraction()
        .safeAreaInset(edge: .bottom) {
            if isSelecting, !selectedIDs.isEmpty {
                MultiSelectionBar(
                    count: selectedIDs.count,
                    onFavorite: {
                        library.setFavorite(selectedSongs, favorite: true)
                    },
                    onAddToPlaylist: {
                        playlistPickerSongs = selectedSongs
                        showsPlaylistPicker = true
                    },
                    onDelete: {
                        library.removeSongs(selectedSongs, from: playlist)
                        selectedIDs.removeAll()
                        isSelecting = false
                    }
                )
            }
        }
        .sheet(isPresented: $showsAddSongs) {
            AddSongsToPlaylistSheet(playlist: playlist)
        }
        .sheet(isPresented: $showsPlaylistPicker) {
            PlaylistPickerSheet(songs: playlistPickerSongs)
        }
        .lyricsImporter(target: $lyricsTarget, isPresented: $showsLyricsImporter)
        .alert("重命名歌单", isPresented: $showsRename) {
            TextField("歌单名称", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                library.renamePlaylist(playlist, to: renameText)
            }
        }
        .alert(
            "删除歌单“\(playlist.name)”？",
            isPresented: $showsDelete
        ) {
            Button("删除歌单", role: .destructive) {
                library.deletePlaylist(playlist)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只会删除歌单，不会删除资料库中的歌曲。")
        }
        .fileExporter(
            isPresented: $showsExporter,
            document: transferDocument,
            contentType: .json,
            defaultFilename: playlist.name
        ) { result in
            if case let .failure(error) = result {
                transferError = error.localizedDescription
            }
        }
        .alert("导出失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(
                columns: [
                    GridItem(
                        .adaptive(minimum: gridMinimum),
                        spacing: gridSpacing
                    )
                ],
                spacing: gridSpacing
            ) {
                ForEach(songs) { song in
                    SongGridCell(
                        song: song,
                        isSelecting: isSelecting,
                        isSelected: selectedIDs.contains(song.id),
                        isCurrent: player.currentSong?.id == song.id,
                        isPlaying: player.isPlaying
                    )
                    .contextMenu {
                        Button {
                            library.toggleFavorite(song)
                        } label: {
                            Label(
                                song.isFavorite ? "取消喜爱" : "加入喜爱",
                                systemImage: song.isFavorite ? "heart.slash" : "heart"
                            )
                        }
                        Button {
                            playlistPickerSongs = [song]
                            showsPlaylistPicker = true
                        } label: {
                            Label("加入其他歌单", systemImage: "text.badge.plus")
                        }
                        Button {
                            lyricsTarget = song
                            showsLyricsImporter = true
                        } label: {
                            Label("导入歌词", systemImage: "captions.bubble")
                        }
                        Divider()
                        Button(role: .destructive) {
                            library.removeSongs([song], from: playlist)
                        } label: {
                            Label("从歌单移除", systemImage: "minus.circle")
                        }
                    }
                    .onTapGesture {
                        handleTap(song)
                    }
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .animation(.snappy(duration: 0.24), value: songs.map(\.id))
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
    }

    private func handleTap(_ song: Song) {
        if isSelecting {
            if selectedIDs.contains(song.id) {
                selectedIDs.remove(song.id)
            } else {
                selectedIDs.insert(song.id)
            }
        } else {
            player.play(
                song: song,
                in: playlist.orderedSongs,
                title: playlist.name
            )
        }
    }

    private func exportPlaylist() {
        do {
            transferDocument = TransferDocument(data: try library.exportPlaylist(playlist))
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private var gridMinimum: CGFloat {
        switch settings.gridDensity {
        case .compact: return 96
        case .comfortable: return 150
        case .large: return 185
        }
    }

    private var gridSpacing: CGFloat {
        settings.gridDensity == .compact ? 11 : 15
    }
}

private struct AddSongsToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Query private var songs: [Song]

    let playlist: Playlist
    @State private var searchText = ""
    @State private var selectedIDs = Set<UUID>()

    private var existingIDs: Set<UUID> {
        Set(playlist.items.compactMap { $0.song?.id })
    }

    private var filteredSongs: [Song] {
        let source = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? songs
            : songs.filter {
                $0.title.localizedCaseInsensitiveContains(searchText)
                    || $0.artist.localizedCaseInsensitiveContains(searchText)
                    || $0.album.localizedCaseInsensitiveContains(searchText)
            }
        return source.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List(filteredSongs) { song in
                Button {
                    guard !existingIDs.contains(song.id) else { return }
                    if selectedIDs.contains(song.id) {
                        selectedIDs.remove(song.id)
                    } else {
                        selectedIDs.insert(song.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        ArtworkView(song: song, cornerRadius: 9)
                            .frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(song.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(song.displayArtist)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if existingIDs.contains(song.id) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.secondary)
                        } else {
                            SelectionCheckmark(isSelected: selectedIDs.contains(song.id))
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(existingIDs.contains(song.id))
            }
            .navigationTitle("添加歌曲")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索资料库")
            .dismissesKeyboardOnInteraction()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        let selected = songs.filter { selectedIDs.contains($0.id) }
                        library.addSongs(selected, to: playlist)
                        dismiss()
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
        }
    }
}
