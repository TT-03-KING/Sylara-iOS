import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LibraryView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var searchText = ""
    @AppStorage("sylara.ios.libraryViewStyle") private var viewStyle: LibraryViewStyle = .grid
    @State private var showsImporter = false
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var playlistPickerSongs: [Song] = []
    @State private var showsPlaylistPicker = false
    @State private var showsDeleteConfirmation = false
    @State private var lyricsTarget: Song?
    @State private var showsLyricsImporter = false

    /// The rendered order, recomputed only when one of its real inputs changes.
    ///
    /// This used to be a computed property, so every redraw re-filtered and
    /// re-sorted the whole library. The player publishes a time update five
    /// times a second, which meant a full sort of the library at that rate for
    /// as long as a song was playing.
    @State private var displayedSongs: [Song] = []

    private var filteredSongs: [Song] { displayedSongs }

    private var selectedSongs: [Song] {
        songs.filter { selectedIDs.contains($0.id) }
    }

    /// Cheap value that changes only when the visible set or its order does.
    /// Comparing it lets the grid animate on real changes instead of on every
    /// playback tick.
    private var displayedOrderKey: [UUID] {
        displayedSongs.map(\.id)
    }

    private func refreshDisplayedSongs() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: [Song]
        if query.isEmpty {
            source = songs
        } else {
            source = songs.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || $0.artist.localizedCaseInsensitiveContains(query)
                    || $0.album.localizedCaseInsensitiveContains(query)
            }
        }
        let sorted = SongSorting.sort(source, by: settings.librarySort)
        if sorted.map(\.id) != displayedSongs.map(\.id) {
            displayedSongs = sorted
        }
    }

    var body: some View {
        @Bindable var settings = settings

        return Group {
            if songs.isEmpty {
                EmptyStateView(
                    icon: "music.note.list",
                    title: "资料库还是空的",
                    message: "导入本地音频，或从系统媒体库读取歌曲。",
                    actionTitle: "导入歌曲",
                    action: { showsImporter = true }
                )
            } else if filteredSongs.isEmpty {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "暂无相关歌曲",
                    message: "换个搜索词试试呢~"
                )
            } else {
                songContent
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "歌曲")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                // While searching, the floating overlay carries the selection
                // controls. Showing both put two toggles for the same state on
                // screen at once, in opposite visual states.
                if !songs.isEmpty, !isSearching {
                    Button {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs.removeAll()
                        }
                    } label: {
                        Image(systemName: isSelecting ? "checkmark.circle.fill" : "checkmark.circle")
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(isSelecting ? "完成选择" : "选择歌曲")
                    .tint(.primary)
                }

                Button {
                    viewStyle = viewStyle == .grid ? .list : .grid
                } label: {
                    Image(systemName: viewStyle == .grid ? "list.bullet" : "square.grid.2x2")
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("切换显示方式")
                .tint(.primary)

                sortMenu

                Menu {
                    Button {
                        showsImporter = true
                    } label: {
                        Label("导入本地文件", systemImage: "folder.badge.plus")
                    }
                    Button {
                        Task {
                            await library.importSystemMediaLibrary()
                        }
                    } label: {
                        Label("从系统媒体库导入", systemImage: "music.note.list")
                    }
                } label: {
                    Image(systemName: "plus")
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("添加歌曲")
                .tint(.primary)
            }
        }
        .searchable(text: $searchText, prompt: "搜索歌曲、歌手或专辑")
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
                        showsDeleteConfirmation = true
                    }
                )
                // No manual mini-player offset here: this inset is applied inside
                // the one RootView already installs for the mini player, so the
                // bar is stacked above it automatically. Adding
                // `miniPlayerTotalHeight` on top left a dead gap the height of the
                // player and reserved that space twice in `listBottomPadding`.
            }
        }
        .sheet(isPresented: $showsImporter) {
            AudioDocumentPicker(
                onSelect: { urls in
                    showsImporter = false
                    // Only the store is captured: reaching through the view here
                    // would pull `Song` (not `Sendable`) into the task.
                    Task {
                        await library.importPickedFiles(urls)
                    }
                },
                onCancel: {
                    showsImporter = false
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showsPlaylistPicker) {
            PlaylistPickerSheet(songs: playlistPickerSongs)
        }
        .lyricsImporter(target: $lyricsTarget, isPresented: $showsLyricsImporter)
        .alert(
            "删除所选歌曲？",
            isPresented: $showsDeleteConfirmation
        ) {
            Button("删除 \(selectedIDs.count) 首歌曲", role: .destructive) {
                player.handleDeletedSongs(selectedSongs)
                library.deleteSongs(selectedSongs)
                selectedIDs.removeAll()
                isSelecting = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("导入的文件会同时从 Sylara 沙盒中移除。")
        }
        .overlay {
            if let progress = library.importProgress {
                ImportProgressOverlay(progress: progress)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isSearching, !filteredSongs.isEmpty {
                HStack(spacing: 10) {
                    Button(isSelecting ? "完成" : "选择") {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs.removeAll()
                        }
                    }
                    if isSelecting {
                        Button("全选") {
                            selectedIDs.formUnion(filteredSongs.map(\.id))
                        }
                    }
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.plain)
                .padding(.horizontal, Sp.m)
                .padding(.vertical, Sp.s)
                .glassPanel(cornerRadius: Rd.card)
                .padding(.top, Sp.xs + Sp.xxs)
                .padding(.trailing, Sp.l)
            }
        }
        .onAppear { refreshDisplayedSongs() }
        .onChange(of: searchText) { _, _ in refreshDisplayedSongs() }
        .onChange(of: settings.librarySort) { _, _ in refreshDisplayedSongs() }
        .onChange(of: songs.count) { _, _ in refreshDisplayedSongs() }
        // The store bumps this whenever a value that takes part in the sort
        // changes — a repaired tag, a backfilled timestamp — so the cached order
        // is rebuilt without re-sorting on every redraw.
        .onChange(of: library.sortRevision) { _, _ in refreshDisplayedSongs() }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var songContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                switch viewStyle {
                case .grid:
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: gridMinimum),
                                spacing: gridSpacing
                            )
                        ],
                        spacing: gridSpacing
                    ) {
                        ForEach(filteredSongs) { song in
                            songCell(song)
                        }
                    }
                    .padding(.horizontal, Sp.gutter)
                    .padding(.top, Sp.s)
                    .padding(.bottom, listBottomPadding)
                    .animation(Motion.cell, value: displayedOrderKey)

                case .list:
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSongs) { song in
                            songRow(song)
                            Divider()
                                // Lines up with the text column, so the list
                                // reads as a single left edge.
                                .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                        }
                    }
                    .padding(.top, Sp.s)
                    .padding(.bottom, listBottomPadding)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    /// Clears the mini player, and the selection bar when it is showing.
    ///
    /// The scrolling content sits *inside* the safe-area insets that RootView and
    /// this view install, so it only has to clear the height of the chrome that
    /// the insets do not already account for — the mini player is contributed by
    /// the inset and must not be counted a second time here.
    private var listBottomPadding: CGFloat {
        var inset = Sp.l
        if isSelecting, !selectedIDs.isEmpty {
            inset += LayoutMetrics.miniPlayerTotalHeight
        }
        return inset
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
            songContextMenu(for: song)
        }
        .onTapGesture {
            handleTap(song)
        }
        // A search keystroke filters the list, which would otherwise replay the
        // insert/remove transition for the whole grid on every character.
        .transition(
            isSearching
                ? .identity
                : .scale(scale: 0.96).combined(with: .opacity)
        )
    }

    private func songRow(_ song: Song) -> some View {
        SongListRow(
            song: song,
            isSelecting: isSelecting,
            isSelected: selectedIDs.contains(song.id),
            isCurrent: player.currentSong?.id == song.id,
            isPlaying: player.isPlaying
        )
        .padding(.horizontal, Sp.gutter)
        .padding(.vertical, Sp.s + 1)
        .contextMenu {
            songContextMenu(for: song)
        }
        .onTapGesture {
            handleTap(song)
        }
    }

    private var sortMenu: some View {
        @Bindable var settings = settings

        return Menu {
            Picker("排序方式", selection: $settings.librarySort) {
                ForEach(LibrarySort.allCases) { option in
                    Label(option.title, systemImage: option.icon).tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .foregroundStyle(.primary)
        }
        .tint(.primary)
        .accessibilityLabel("排序方式")
    }

    @ViewBuilder
    private func songContextMenu(for song: Song) -> some View {
        Button {
            library.toggleFavorite(song)
        } label: {
            Label(song.isFavorite ? "取消喜爱" : "加入喜爱", systemImage: song.isFavorite ? "heart.slash" : "heart")
        }
        Button {
            playlistPickerSongs = [song]
            showsPlaylistPicker = true
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
        Button {
            lyricsTarget = song
            showsLyricsImporter = true
        } label: {
            Label("导入歌词", systemImage: "captions.bubble")
        }
        Divider()
        Button(role: .destructive) {
            player.handleDeletedSongs([song])
            library.deleteSongs([song])
        } label: {
            Label("从资料库删除", systemImage: "trash")
        }
    }

    private func handleTap(_ song: Song) {
        if isSelecting {
            if selectedIDs.contains(song.id) {
                selectedIDs.remove(song.id)
            } else {
                selectedIDs.insert(song.id)
            }
        } else {
            // Hand the player exactly what the user sees, in the order shown, so
            // the queue matches the list they tapped in.
            let queue = displayedSongs.isEmpty
                ? SongSorting.sort(songs, by: settings.librarySort)
                : displayedSongs
            player.play(song: song, in: queue, title: "全部歌曲")
            // Starting a song should get the keyboard out of the way.
            Self.endSearchEditing()
        }
    }

    private var gridMinimum: CGFloat {
        settings.gridDensity.minimumCellWidth
    }

    private var gridSpacing: CGFloat {
        settings.gridDensity.spacing
    }
}

private enum LibraryViewStyle: String {
    case grid
    case list
}
