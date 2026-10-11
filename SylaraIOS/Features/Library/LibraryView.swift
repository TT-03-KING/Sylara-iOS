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
    @State private var headerVisible = true
    @State private var lastScrollOffset: CGFloat = 0
    @FocusState private var isSearchFocused: Bool

    private let libraryHeaderHeight: CGFloat = 96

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
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .top) {
            libraryHeader
                .offset(y: headerVisible ? 0 : -(libraryHeaderHeight + 24))
                .animation(.easeOut(duration: 0.2), value: headerVisible)
        }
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
    }

    @ViewBuilder
    private var songContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: 0)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: LibraryScrollOffsetKey.self,
                                value: proxy.frame(in: .named(libraryScrollSpace)).minY
                            )
                        }
                    )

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
                    .padding(.top, libraryHeaderHeight + 8)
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
                    .padding(.top, libraryHeaderHeight + 8)
                    .padding(.bottom, player.hasCurrentSong ? 76 : 24)
                }
            }
        }
        .coordinateSpace(.named(libraryScrollSpace))
        .scrollIndicators(.hidden)
        // Tapping the list or scrolling puts the keyboard away, but taps on the
        // search field itself (which lives in the header overlay) do not.
        .scrollDismissesKeyboard(.immediately)
        .simultaneousGesture(
            TapGesture().onEnded {
                isSearchFocused = false
            }
        )
        .onPreferenceChange(LibraryScrollOffsetKey.self) { offset in
            handleScroll(offset)
        }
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
        .onAppear {
            library.verifyTagsIfNeeded(song)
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
        .onAppear {
            library.verifyTagsIfNeeded(song)
        }
    }

    // MARK: - Immersive header

    private var libraryHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 16) {
                Text("歌曲")
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if !songs.isEmpty {
                    headerButton(
                        systemImage: isSelecting ? "checkmark.circle.fill" : "checkmark.circle",
                        label: isSelecting ? "完成选择" : "选择歌曲"
                    ) {
                        isSelecting.toggle()
                        if !isSelecting {
                            selectedIDs.removeAll()
                        }
                    }
                }

                headerButton(
                    systemImage: viewStyle == .grid ? "list.bullet" : "square.grid.2x2",
                    label: "切换显示方式"
                ) {
                    viewStyle = viewStyle == .grid ? .list : .grid
                }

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
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 30, height: 30)
                }
                .accessibilityLabel("添加歌曲")
            }

            searchField
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(.primary.opacity(0.08))
                .frame(height: 0.5)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索歌曲、歌手或专辑", text: $searchText)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(.thinMaterial, in: Capsule())
        .overlay {
            Capsule()
                .stroke(.primary.opacity(0.08), lineWidth: 0.5)
        }
    }

    private func headerButton(
        systemImage: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Hides the header while the user scrolls down and brings it back on any
    /// upward scroll, for a full screen browsing feel. The bottom bars are not
    /// affected.
    private func handleScroll(_ offset: CGFloat) {
        let delta = offset - lastScrollOffset
        lastScrollOffset = offset

        if offset > -12 {
            if !headerVisible {
                headerVisible = true
            }
            return
        }
        guard abs(delta) > 6 else { return }
        if delta < 0, headerVisible {
            headerVisible = false
        } else if delta > 0, !headerVisible {
            headerVisible = true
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
            isSearchFocused = false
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

/// Coordinate space and preference used to know how far the library content is
/// scrolled, which drives the immersive header.
private let libraryScrollSpace = "sylara.library.scroll"

private struct LibraryScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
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
