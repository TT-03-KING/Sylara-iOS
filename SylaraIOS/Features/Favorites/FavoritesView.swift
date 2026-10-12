import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct FavoritesView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var searchText = ""
    @AppStorage("sylara.ios.favoritesViewStyle") private var viewStyle: FavoritesViewStyle = .grid
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var playlistPickerSongs: [Song] = []
    @State private var showsPlaylistPicker = false
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var showsAudioImporter = false
    @State private var transferError: String?
    @State private var lyricsTarget: Song?
    @State private var showsLyricsImporter = false
    @State private var showsBatchPicker = false

    private var favorites: [Song] {
        songs.filter(\.isFavorite)
    }

    private var filteredSongs: [Song] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return favorites
        }
        return favorites.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || $0.artist.localizedCaseInsensitiveContains(searchText)
                || $0.album.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedSongs: [Song] {
        songs.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if favorites.isEmpty {
                EmptyStateView(
                    icon: "heart",
                    title: "还没有喜爱的歌曲",
                    message: "在歌曲菜单中点击心形按钮，喜爱的歌曲会统一出现在这里。"
                )
            } else if filteredSongs.isEmpty {
                EmptyStateView(
                    icon: "magnifyingglass",
                    title: "暂无相关歌曲",
                    message: "换个搜索词试试呢~"
                )
            } else {
                content
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                PageTitle(title: "喜爱")
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if !favorites.isEmpty {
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
                .tint(.primary)

                Menu {
                    Button {
                        showsAudioImporter = true
                    } label: {
                        Label("导入本地歌曲", systemImage: "folder.badge.plus")
                    }
                    Button {
                        showsBatchPicker = true
                    } label: {
                        Label("从资料库批量添加", systemImage: "text.badge.plus")
                    }
                    Divider()
                    Button {
                        exportFavorites()
                    } label: {
                        Label("导出喜爱歌单", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        showsImporter = true
                    } label: {
                        Label("合并导入喜爱歌单", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                .foregroundStyle(.primary)
                }
                .tint(.primary)
            }
        }
        .searchable(text: $searchText, prompt: "在喜爱中搜索")
        .dismissesKeyboardOnInteraction()
        .safeAreaInset(edge: .bottom) {
            if isSelecting, !selectedIDs.isEmpty {
                MultiSelectionBar(
                    count: selectedIDs.count,
                    onFavorite: {
                        library.setFavorite(selectedSongs, favorite: false)
                    },
                    onAddToPlaylist: {
                        playlistPickerSongs = selectedSongs
                        showsPlaylistPicker = true
                    },
                    onDelete: nil
                )
            }
        }
        .sheet(isPresented: $showsPlaylistPicker) {
            PlaylistPickerSheet(songs: playlistPickerSongs)
        }
        .sheet(isPresented: $showsBatchPicker) {
            AddFavoritesSheet()
        }
        .lyricsImporter(target: $lyricsTarget, isPresented: $showsLyricsImporter)
        .fileExporter(
            isPresented: $showsExporter,
            document: transferDocument,
            contentType: .json,
            defaultFilename: "Sylara-Favorites"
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
            importFavorites(result)
        }
        .sheet(isPresented: $showsAudioImporter) {
            AudioDocumentPicker(
                onSelect: { urls in
                    showsAudioImporter = false
                    Task {
                        await library.importPickedFiles(urls, markFavorite: true)
                    }
                },
                onCancel: {
                    showsAudioImporter = false
                }
            )
            .ignoresSafeArea()
        }
        .overlay {
            if let progress = library.importProgress {
                ImportProgressOverlay(progress: progress)
            }
        }
        .alert("文件操作失败", isPresented: errorBinding) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(transferError ?? "未知错误")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch viewStyle {
        case .grid:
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
                    ForEach(filteredSongs) { song in
                        SongGridCell(
                            song: song,
                            isSelecting: isSelecting,
                            isSelected: selectedIDs.contains(song.id),
                            isCurrent: player.currentSong?.id == song.id,
                            isPlaying: player.isPlaying
                        )
                        .contextMenu {
                            contextMenu(for: song)
                        }
                        .onTapGesture {
                            handleTap(song)
                        }
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, player.hasCurrentSong ? 92 : 24)
                .animation(.snappy(duration: 0.24), value: filteredSongs.map(\.id))
            }
        case .list:
            List(filteredSongs) { song in
                SongListRow(
                    song: song,
                    isSelecting: isSelecting,
                    isSelected: selectedIDs.contains(song.id),
                    isCurrent: player.currentSong?.id == song.id,
                    isPlaying: player.isPlaying
                )
                .contextMenu {
                    contextMenu(for: song)
                }
                .onTapGesture {
                    handleTap(song)
                }
            }
            .listStyle(.plain)
            .safeAreaPadding(.bottom, player.hasCurrentSong ? 76 : 0)
        }
    }

    @ViewBuilder
    private func contextMenu(for song: Song) -> some View {
        Button {
            library.toggleFavorite(song)
        } label: {
            Label("取消喜爱", systemImage: "heart.slash")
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
    }

    private func handleTap(_ song: Song) {
        if isSelecting {
            if selectedIDs.contains(song.id) {
                selectedIDs.remove(song.id)
            } else {
                selectedIDs.insert(song.id)
            }
        } else {
            player.play(song: song, in: favorites, title: "喜爱")
        }
    }

    private func exportFavorites() {
        do {
            transferDocument = TransferDocument(data: try library.exportFavorites())
            showsExporter = true
        } catch {
            transferError = error.localizedDescription
        }
    }

    private func importFavorites(_ result: Result<[URL], Error>) {
        guard case let .success(urls) = result, let url = urls.first else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: url)
            library.importFavorites(from: data)
        } catch {
            transferError = error.localizedDescription
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { transferError != nil },
            set: { if !$0 { transferError = nil } }
        )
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

private enum FavoritesViewStyle: String {
    case grid
    case list
}

/// Picks songs from the library and marks them all as favorites at once, like
/// the playlist "add songs" sheet.
private struct AddFavoritesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Query private var songs: [Song]

    @State private var searchText = ""
    @State private var selectedIDs = Set<UUID>()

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
                    if selectedIDs.contains(song.id) {
                        selectedIDs.remove(song.id)
                    } else {
                        selectedIDs.insert(song.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        ArtworkView(song: song, cornerRadius: 9, maxSide: 220)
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
                        if song.isFavorite {
                            Image(systemName: "heart.fill")
                                .foregroundStyle(.pink)
                        }
                        SelectionCheckmark(isSelected: selectedIDs.contains(song.id))
                    }
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("从资料库添加")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索资料库")
            .dismissesKeyboardOnInteraction()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("收藏 \(selectedIDs.count) 首") {
                        let selected = songs.filter { selectedIDs.contains($0.id) }
                        library.setFavorite(selected, favorite: true)
                        dismiss()
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
        }
    }
}
