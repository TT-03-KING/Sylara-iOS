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

    private var filteredSongs: [Song] {
        let source = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? songs
            : songs.filter {
                $0.title.localizedCaseInsensitiveContains(searchText)
                    || $0.artist.localizedCaseInsensitiveContains(searchText)
                    || $0.album.localizedCaseInsensitiveContains(searchText)
            }
        return sorted(source)
    }

    private var selectedSongs: [Song] {
        songs.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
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
                if !songs.isEmpty {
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
                // Keep the action bar above the mini player instead of letting
                // it sit underneath.
                .padding(.bottom, player.hasCurrentSong ? 66 : 0)
            }
        }
        .sheet(isPresented: $showsImporter) {
            AudioDocumentPicker(
                onSelect: { urls in
                    showsImporter = false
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
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassPanel(cornerRadius: 15)
                .padding(.top, 6)
                .padding(.trailing, 14)
            }
        }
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
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .animation(.snappy(duration: 0.24), value: filteredSongs.map(\.id))

                case .list:
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSongs) { song in
                            songRow(song)
                            Divider()
                                .padding(.leading, 74)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, player.hasCurrentSong ? 76 : 24)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func songCell(_ song: Song) -> some View {
        SongGridCell(
            song: song,
            isSelecting: isSelecting,
            isSelected: selectedIDs.contains(song.id),
            isCurrent: player.currentSong?.id == song.id,
            isPlaying: player.isPlaying
        )
        .contextMenu {
            songContextMenu(for: song)
        }
        .onTapGesture {
            handleTap(song)
        }
        .transition(.scale(scale: 0.96).combined(with: .opacity))
    }

    private func songRow(_ song: Song) -> some View {
        SongListRow(
            song: song,
            isSelecting: isSelecting,
            isSelected: selectedIDs.contains(song.id),
            isCurrent: player.currentSong?.id == song.id,
            isPlaying: player.isPlaying
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contextMenu {
            songContextMenu(for: song)
        }
        .onTapGesture {
            handleTap(song)
        }
    }

    private var sortMenu: some View {
        Menu {
            ForEach(LibrarySort.allCases) { option in
                Button {
                    settings.librarySort = option
                } label: {
                    if settings.librarySort == option {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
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
            player.play(song: song, in: sorted(songs), title: "全部歌曲")
            // Starting a song should get the keyboard out of the way.
            Self.endSearchEditing()
        }
    }

    private func sorted(_ source: [Song]) -> [Song] {
        switch settings.librarySort {
        case .recent:
            return source.sorted { $0.dateAdded > $1.dateAdded }
        case .title:
            return source.sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        case .artist:
            return source.sorted {
                let artistOrder = $0.artist.localizedStandardCompare($1.artist)
                if artistOrder == .orderedSame {
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                return artistOrder == .orderedAscending
            }
        case .album:
            return source.sorted {
                let albumOrder = $0.album.localizedStandardCompare($1.album)
                if albumOrder == .orderedSame {
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                return albumOrder == .orderedAscending
            }
        case .modified:
            return source.sorted {
                ($0.modifiedAt ?? $0.dateAdded) > ($1.modifiedAt ?? $1.dateAdded)
            }
        case .playCount:
            return source.sorted { $0.playCount > $1.playCount }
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

private enum LibraryViewStyle: String {
    case grid
    case list
}

private struct AudioDocumentPicker: UIViewControllerRepresentable {
    let onSelect: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.audio],
            asCopy: false
        )
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onSelect: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onSelect: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onSelect = onSelect
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            onSelect(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
