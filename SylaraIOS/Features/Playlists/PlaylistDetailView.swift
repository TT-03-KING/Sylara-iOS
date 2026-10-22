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
    @State private var showsCoverPicker = false

    /// The whole playlist in the user's chosen order, ignoring the search box.
    ///
    /// `songs` is the filtered view; "play all" and the queue both need the full
    /// list, so the two are kept as separate properties rather than one being
    /// derived from the other.
    private var orderedSongs: [Song] {
        SongSorting.sortPlaylist(playlist.orderedSongs, by: settings.playlistSort)
    }

    private var songs: [Song] {
        let ordered = orderedSongs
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
        // Based on the resolved songs, not `items.count`: an item whose song
        // relationship is nil (the song was deleted) leaves `items` non-empty
        // while there is nothing left to play, and the empty state should key off
        // what can actually be shown.
        let isPlaylistEmpty = playlist.orderedSongs.isEmpty

        Group {
            if isPlaylistEmpty {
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
        // The title lives in the content, not the navigation bar. As a
        // `.principal` toolbar item it shared the bar with a select button on one
        // side and three icons on the other, which left roughly a third of the
        // width for the name — "城市通勤" already clipped to "城市…".
        .safeAreaInset(edge: .top, spacing: 0) {
            header(isEmpty: isPlaylistEmpty)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isPlaylistEmpty {
                    Button(isSelecting ? "完成" : "选择") {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs.removeAll()
                        }
                    }
                }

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
                        showsCoverPicker = true
                    } label: {
                        Label("选择封面", systemImage: "photo.on.rectangle")
                    }
                    if playlist.hasCustomCover {
                        Button {
                            library.setPlaylistCover(nil, for: playlist)
                            library.notify("已恢复自动封面")
                        } label: {
                            Label("恢复自动封面", systemImage: "arrow.uturn.backward")
                        }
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
        .sheet(isPresented: $showsCoverPicker) {
            PlaylistCoverPickerSheet(playlist: playlist)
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

    private var sortMenu: some View {
        @Bindable var settings = settings

        return Menu {
            Picker("排序方式", selection: $settings.playlistSort) {
                ForEach(PlaylistSort.allCases) { option in
                    Label(option.title, systemImage: option.icon).tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .accessibilityLabel("排序方式")
    }

    /// Label for the primary play button, worded for what it will actually do.
    ///
    /// In a shuffled mode the button starts on a random song, so calling it
    /// "播放" would be misleading — it says "随机播放" there instead.
    private var playButtonTitle: String {
        switch player.playbackMode {
        case .sequential: return "播放"
        case .trueRandom, .stableRandom: return "随机播放"
        }
    }

    /// Title, count and the actions that act on the whole playlist.
    ///
    /// Laid out as its own band under the navigation bar so the name gets the
    /// full width and wraps rather than being truncated to make room for icons.
    private func header(isEmpty: Bool) -> some View {
        VStack(alignment: .leading, spacing: Sp.s) {
            VStack(alignment: .leading, spacing: Sp.xxs) {
                Text(playlist.name)
                    .font(Ty.pageTitle)
                    // Two lines is enough for any reasonable name and still
                    // leaves the grid most of the screen.
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .accessibilityAddTraits(.isHeader)
                // `playlist.items.count` would count entries whose song was
                // deleted; the resolved count is what the grid actually shows.
                Text("\(playlist.orderedSongs.count) 首歌曲")
                    .font(Ty.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            if !isEmpty {
                HStack(spacing: Sp.s) {
                    Button {
                        // Delegated to the player, which chooses the opening song
                        // from the current playback mode: sequential starts at the
                        // top, the shuffled modes start on a random song.
                        //
                        // Plays the whole playlist, not the search results: the
                        // button is labelled for the playlist, and queueing only
                        // what happens to match the search box would be a silence
                        // trap once the user clears it.
                        player.playAll(in: orderedSongs, title: playlist.name)
                    } label: {
                        Label(playButtonTitle, systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, Sp.m)
                            .padding(.vertical, Sp.xs + 2)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(playButtonTitle)

                    Spacer(minLength: Sp.xs)

                    sortMenu
                        // `contentShape` so the whole 44pt square is tappable; a
                        // bare Image only hit-tests its own glyph bounds.
                        .minimumHitTarget()
                }
            }
        }
        .padding(.horizontal, Sp.gutter)
        .padding(.top, Sp.xs)
        .padding(.bottom, Sp.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Matches the grid behind it so the band does not read as a separate
        // panel floating over the list.
        .background(Color(uiColor: .systemGroupedBackground))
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
                        isPlaying: player.isPlaying,
                        cornerRadius: CGFloat(settings.artworkCornerRadius)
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
            .padding(.horizontal, Sp.gutter)
            .padding(.top, Sp.s)
            .padding(.bottom, LayoutMetrics.miniPlayerTotalHeight + Sp.l)
            .animation(Motion.cell, value: songs.map(\.id))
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
            // Queue what the user is looking at, in the order shown. Passing the
            // raw `playlist.orderedSongs` ignored the chosen sort, so tapping a
            // song in a title-sorted playlist queued the manual order instead.
            let queue = songs.isEmpty ? orderedSongs : songs
            player.play(
                song: song,
                in: queue,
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
        settings.gridDensity.minimumCellWidth
    }

    private var gridSpacing: CGFloat {
        settings.gridDensity.spacing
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
        // A picker reads best alphabetically, but still through the shared
        // comparator so the order is total and never flickers.
        return SongSorting.sort(source, by: LibrarySort.title)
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
