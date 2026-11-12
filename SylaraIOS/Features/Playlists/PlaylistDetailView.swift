import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Which sheet the detail screen is presenting.
///
/// One enum rather than several `Bool` states driving several `.sheet`
/// modifiers: stacking multiple sheet modifiers on the same view is undefined
/// behaviour — on some iOS builds only the last one ever presents, so the
/// other menu entries look dead (the same trap as two `.fileImporter`s, and
/// the same fix already used by the online tab's `OnlineSheet`).
private enum PlaylistSheet: Identifiable {
    case addSongs
    case playlistPicker([Song])
    case coverPicker
    case lyrics(Song)

    var id: String {
        switch self {
        case .addSongs:
            return "addSongs"
        case .playlistPicker(let songs):
            return "playlistPicker-\(songs.map(\.id))"
        case .coverPicker:
            return "coverPicker"
        case .lyrics(let song):
            return "lyrics-\(song.id.uuidString)"
        }
    }
}

struct PlaylistDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    let playlist: Playlist
    @State private var searchText = ""
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var sheet: PlaylistSheet?
    @State private var showsRename = false
    @State private var renameText = ""
    @State private var showsDelete = false
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var transferError: String?
    /// Whether the playlist is shown as a draggable list. Edit mode is how a
    /// playlist gets reordered: a grid has no natural "drag a row" gesture.
    @State private var isEditingOrder = false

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
                VStack(spacing: 0) {
                    EmptyStateView(
                        icon: "music.note.badge.plus",
                        title: "请先添加歌曲",
                        message: "点击右上角加号，从资料库中选择歌曲加入这个歌单。",
                        actionTitle: "添加歌曲",
                        action: { sheet = .addSongs }
                    )
                    Spacer(minLength: 0)
                }
            } else if songs.isEmpty {
                VStack(spacing: 0) {
                    EmptyStateView(
                        icon: "magnifyingglass",
                        title: "暂无相关歌曲",
                        message: "换个搜索词试试呢~"
                    )
                    Spacer(minLength: 0)
                }
            } else {
                grid
            }
        }
        // A manual order is the playlist's own order, so a drag only means
        // something while the sort is `.manual` and nothing is filtered out.
        .environment(\.editMode, .constant(isEditingOrder ? .active : .inactive))
        // Pushed screens cover the root page, so they need their own copy of the
        // background; this one was plain white rather than grouped grey.
        .pageBackdrop(grouped: false)
        // The title is back in the navigation bar, centred, and everything that
        // acts on the whole playlist is folded into the trailing menu. A bar with
        // a select button on one side and several icons on the other squeezed the
        // name to a third of the width; a single menu leaves it the room it needs
        // while keeping every action one tap away.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(playlist.name)
                        .font(Ty.sectionTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(playlist.orderedSongs.count) 首歌曲")
                        .font(Ty.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                if isEditingOrder {
                    Button("完成") {
                        isEditingOrder = false
                    }
                    .fontWeight(.semibold)
                } else {
                    playlistActionsMenu(isEmpty: isPlaylistEmpty)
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
                        sheet = .playlistPicker(selectedSongs)
                    },
                    onDelete: {
                        library.removeSongs(selectedSongs, from: playlist)
                        selectedIDs.removeAll()
                        isSelecting = false
                    }
                )
            }
        }
        .sheet(item: $sheet) { presented in
            switch presented {
            case .addSongs:
                AddSongsToPlaylistSheet(playlist: playlist)
            case .playlistPicker(let songs):
                PlaylistPickerSheet(songs: songs)
            case .coverPicker:
                PlaylistCoverPickerSheet(playlist: playlist)
            case .lyrics(let song):
                LyricsImportSheet(song: song)
            }
        }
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

    /// Two-way binding to the playlist sort setting.
    ///
    /// Needed because `settings` is an environment object, so the menu's `Picker`
    /// cannot take `$settings.playlistSort` directly the way a `@Bindable` local
    /// would allow.
    private var sortBinding: Binding<PlaylistSort> {
        Binding(
            get: { settings.playlistSort },
            set: { settings.playlistSort = $0 }
        )
    }

    /// Glyph for the primary play button, reflecting what it will do.
    ///
    /// The button is icon-only, so the mode is carried by the symbol rather than
    /// by a word. A shuffled mode shows the shuffle glyph — a plain triangle would
    /// look like "play in order" while it actually starts on a random song.
    private var playGlyph: String {
        switch player.playbackMode {
        case .sequential: return "play.fill"
        case .trueRandom, .stableRandom: return "shuffle"
        }
    }

    /// Spoken label for the play button.
    private var playButtonTitle: String {
        switch player.playbackMode {
        case .sequential: return "播放全部"
        case .trueRandom, .stableRandom: return "随机播放全部"
        }
    }

    /// Everything that acts on the whole playlist, in one trailing menu.
    ///
    /// Play and sort lead the menu: they are the two most frequent actions, so
    /// they sit at the top where the thumb lands first. The rest follow in
    /// ascending label length, and the destructive action sits alone at the
    /// bottom behind a divider.
    @ViewBuilder
    private func playlistActionsMenu(isEmpty: Bool) -> some View {
        Menu {
            if !isEmpty {
                // Play, then sort. Both act on the songs in view rather than on
                // the playlist itself, so they come before the management items.
                Button {
                    player.playAll(in: orderedSongs, title: playlist.name)
                } label: {
                    Label(playButtonTitle, systemImage: playGlyph)
                }

                // A `Picker` inside the menu renders as the current choice with a
                // checkmark, which is clearer than a second-level submenu.
                Picker("排序方式", selection: sortBinding) {
                    ForEach(PlaylistSort.allCases) { option in
                        Label(option.title, systemImage: option.icon).tag(option)
                    }
                }

                // Dragging rows is how the manual order is edited, so the entry
                // point lives right below the sort it depends on.
                Button {
                    settings.playlistSort = .manual
                    isEditingOrder = true
                } label: {
                    Label("调整顺序", systemImage: "arrow.up.arrow.down")
                }

                Divider()

                Button {
                    isSelecting.toggle()
                    if !isSelecting {
                        selectedIDs.removeAll()
                    }
                } label: {
                    Label(isSelecting ? "完成" : "选择", systemImage: "checkmark.circle")
                }
            }
            // 4 characters.
            Button {
                exportPlaylist()
            } label: {
                Label("导出歌单", systemImage: "square.and.arrow.up")
            }
            // 4 characters.
            Button {
                sheet = .addSongs
            } label: {
                Label("添加歌曲", systemImage: "plus")
            }
            // 5 characters.
            Button {
                sheet = .coverPicker
            } label: {
                Label("选择封面", systemImage: "photo.on.rectangle")
            }
            if playlist.hasCustomCover {
                // 6 characters.
                Button {
                    library.setPlaylistCover(nil, for: playlist)
                    library.notify("已恢复自动封面")
                } label: {
                    Label("恢复自动封面", systemImage: "arrow.uturn.backward")
                }
            }
            // 6 characters.
            Button {
                renameText = playlist.name
                showsRename = true
            } label: {
                Label("重命名歌单", systemImage: "pencil")
            }

            Divider()

            // Destructive last, and always below the divider.
            Button(role: .destructive) {
                showsDelete = true
            } label: {
                Label("删除歌单", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("歌单操作")
    }

    private var grid: some View {
        Group {
            if isEditingOrder {
                reorderList
            } else {
                songGrid
            }
        }
    }

    /// The playlist as an editable list, used only while the user arranges it.
    ///
    /// `onMove` writes the new order straight back to the playlist's manual
    /// positions. The sort is pinned to `.manual` when editing starts, so the list
    /// on screen and the order being written cannot disagree.
    private var reorderList: some View {
        List {
            ForEach(orderedSongs) { song in
                HStack(spacing: LayoutMetrics.songRowSpacing) {
                    ArtworkView(song: song, cornerRadius: 9)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title)
                            .font(Ty.rowTitle)
                            .lineLimit(1)
                        Text(song.displayArtist)
                            .font(Ty.rowSubtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .listRowInsets(EdgeInsets(
                    top: Sp.xs,
                    leading: Sp.gutter,
                    bottom: Sp.xs,
                    trailing: Sp.gutter
                ))
            }
            .onMove { source, destination in
                var reordered = orderedSongs
                reordered.move(fromOffsets: source, toOffset: destination)
                library.moveSongs(in: playlist, toOrder: reordered.map(\.id))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: LayoutMetrics.miniPlayerTotalHeight + Sp.l)
        }
    }

    private var songGrid: some View {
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
                    songCell(song)
                }
            }
            .padding(.horizontal, Sp.gutter)
            .padding(.top, Sp.s)
            .padding(.bottom, LayoutMetrics.miniPlayerTotalHeight + Sp.l)
            .animation(Motion.cell, value: songs.map(\.id))
        }
    }

    private func songCell(_ song: Song) -> some View {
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
                sheet = .playlistPicker([song])
            } label: {
                Label("加入其他歌单", systemImage: "text.badge.plus")
            }
            Button {
                sheet = .lyrics(song)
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
