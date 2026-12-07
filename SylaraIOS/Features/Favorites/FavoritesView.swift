import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Which sheet the favorites tab is presenting.
///
/// One enum driving a single `.sheet(item:)` instead of several `Bool` states
/// with several `.sheet` modifiers: stacked sheet modifiers on the same view
/// are undefined behaviour — on some iOS builds only the last one ever
/// presents, which reads to the user as "this button does nothing". The same
/// pattern as `OnlineSheet` in the online tab.
private enum FavoritesSheet: Identifiable {
    case playlistPicker([Song])
    case batchPicker
    case audioImporter
    case lyrics(Song)

    var id: String {
        switch self {
        case .playlistPicker(let songs):
            return "playlistPicker-\(songs.map(\.id))"
        case .batchPicker:
            return "batchPicker"
        case .audioImporter:
            return "audioImporter"
        case .lyrics(let song):
            return "lyrics-\(song.id.uuidString)"
        }
    }
}

struct FavoritesView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(OnlineMusicService.self) private var online
    @Query private var songs: [Song]

    @State private var searchText = ""
    @AppStorage("sylara.ios.favoritesViewStyle") private var viewStyle: FavoritesViewStyle = .grid
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var sheet: FavoritesSheet?
    @State private var transferDocument: TransferDocument?
    @State private var showsExporter = false
    @State private var showsImporter = false
    @State private var transferError: String?
    /// Cached so the view does not re-filter and re-sort on every redraw; the
    /// player publishes five time updates a second.
    @State private var displayedSongs: [Song] = []

    private var favorites: [Song] {
        songs.filter(\.isFavorite)
    }

    private var filteredSongs: [Song] { displayedSongs }

    private func refreshDisplayedSongs() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: [Song]
        if query.isEmpty {
            source = dedupeFavorites(favorites)
        } else {
            source = dedupeFavorites(favorites.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || $0.artist.localizedCaseInsensitiveContains(query)
                    || $0.album.localizedCaseInsensitiveContains(query)
            })
        }
        // `.followLibrary` uses the library's own choice, which is what this tab
        // used to do unconditionally. `.recent` here means 最近**收藏**——
        // 资料库的「最近添加」是按进库时间排的，照搬会让刚收藏的老歌沉底。
        let sorted = SongSorting.sortFavorites(source, by: resolvedSort)
        if sorted.map(\.id) != displayedSongs.map(\.id) {
            displayedSongs = sorted
        }
    }

    /// 喜爱页去重：把这一页当成「本地收藏 + 在线我喜欢」两个歌单的合并视图。
    ///
    /// 同一首歌可能同时有两行——本地文件行和在线流媒体行（搜过/播过的歌都会
    /// 在资料库里留一行）——两行都带红心时页面就出现重复。这里按规范化的
    /// 「标题|歌手」合并成一行：**本地文件优先**（听它不碰网络），在线行只在
    /// 本地没有这份录音时显示。排序在去重之后做，顺序不受影响。
    private func dedupeFavorites(_ list: [Song]) -> [Song] {
        var best: [String: Song] = [:]
        var order: [String] = []
        for song in list {
            let key = Self.favoriteKey(song)
            if let current = best[key] {
                if current.source == .online, song.source != .online {
                    best[key] = song
                }
            } else {
                best[key] = song
                order.append(key)
            }
        }
        return order.compactMap { best[$0] }
    }

    private static func favoriteKey(_ song: Song) -> String {
        let options: String.FoldingOptions = [.caseInsensitive, .diacriticInsensitive]
        let title = song.title
            .folding(options: options, locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let artist = song.artist
            .folding(options: options, locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return title + "|" + artist
    }

    /// This tab's effective sort.
    ///
    /// `.followLibrary` is the default and reproduces the previous behaviour,
    /// where the tab simply mirrored the library setting.
    private var resolvedSort: LibrarySort {
        settings.favoritesSort == .followLibrary
            ? settings.librarySort
            : settings.favoritesSort.resolved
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

                sortMenu

                Menu {
                    Button {
                        sheet = .audioImporter
                    } label: {
                        Label("导入本地歌曲", systemImage: "folder.badge.plus")
                    }
                    Button {
                        sheet = .batchPicker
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
        // Opening 喜爱 pulls 网易云「我喜欢的音乐」: a song liked on the
        // computer belongs in this list, and waiting for a song change to
        // notice it read as "the sync does not work". Throttled upstream.
        .task { await online.pullOnlineLiked() }
        // 浮层而不是 safeAreaInset：条子和播放条一样是浮在内容上的，用浮层才能
        // 保证它落在播放条上方、而不是被播放条盖住。
        .overlay(alignment: .bottom) {
            if isSelecting {
                SelectionActionBar(
                    count: selectedIDs.count,
                    actions: [
                        SelectionAction(title: "取消喜爱", icon: "heart.slash") {
                            library.setFavorite(selectedSongs, favorite: false)
                        },
                        SelectionAction(title: "本地歌单", icon: "music.note.list") {
                            sheet = .playlistPicker(selectedSongs)
                        }
                    ],
                    onCancel: {
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                )
                .transition(.opacity)
            }
        }
        .sheet(item: $sheet) { presented in
            switch presented {
            case .playlistPicker(let songs):
                PlaylistPickerSheet(songs: songs)
            case .batchPicker:
                AddFavoritesSheet()
            case .audioImporter:
                AudioDocumentPicker(
                    onSelect: { urls in
                        sheet = nil
                        Task {
                            await library.importPickedFiles(urls, markFavorite: true)
                        }
                    },
                    onCancel: {
                        sheet = nil
                    }
                )
                .ignoresSafeArea()
            case .lyrics(let song):
                LyricsImportSheet(song: song)
            }
        }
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
        .onAppear { refreshDisplayedSongs() }
        .onChange(of: searchText) { _, _ in refreshDisplayedSongs() }
        // The library sort still matters even when this tab defers to it, so both
        // settings have to trigger a rebuild.
        .onChange(of: settings.librarySort) { _, _ in refreshDisplayedSongs() }
        .onChange(of: settings.favoritesSort) { _, _ in refreshDisplayedSongs() }
        .onChange(of: favorites.count) { _, _ in refreshDisplayedSongs() }
        .onChange(of: library.sortRevision) { _, _ in refreshDisplayedSongs() }
    }

    private var sortMenu: some View {
        @Bindable var settings = settings

        return Menu {
            Picker("排序方式", selection: $settings.favoritesSort) {
                ForEach(FavoritesSort.allCases) { option in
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
                            isPlaying: player.isPlaying,
                            cornerRadius: CGFloat(settings.artworkCornerRadius)
                        )
                        .contextMenu {
                            contextMenu(for: song)
                        }
                        .onTapGesture {
                            handleTap(song)
                        }
                        .transition(
                            isSearching
                                ? .identity
                                : .scale(scale: 0.96).combined(with: .opacity)
                        )
                    }
                }
                .padding(.horizontal, Sp.gutter)
                .padding(.top, Sp.s)
                .padding(.bottom, listBottomPadding)
                .animation(Motion.cell, value: displayedOrderKey)
            }
        case .list:
            // ScrollView + LazyVStack, the same construction as the 音乐 tab —
            // a `List` paints its own row surfaces that read as flat white or
            // black bands over the page background, where the library tab's
            // rows sit straight on the wallpaper.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredSongs) { song in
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
                            contextMenu(for: song)
                        }
                        .onTapGesture {
                            handleTap(song)
                        }
                        Divider()
                            .padding(.leading, LayoutMetrics.songRowSeparatorInset)
                    }
                }
                .padding(.top, Sp.s)
                .padding(.bottom, listBottomPadding)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var displayedOrderKey: [UUID] {
        displayedSongs.map(\.id)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Clears the mini player, and the selection bar when it is showing.
    private var listBottomPadding: CGFloat {
        var inset = LayoutMetrics.miniPlayerTotalHeight + Sp.l
        if isSelecting {
            inset += LayoutMetrics.miniPlayerHeight + Sp.m
        }
        return inset
    }

    @ViewBuilder
    private func contextMenu(for song: Song) -> some View {
        Button {
            library.toggleFavorite(song)
        } label: {
            Label("取消喜爱", systemImage: "heart.slash")
        }
        Button {
            sheet = .playlistPicker([song])
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
        Button {
            sheet = .lyrics(song)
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
            // The queue has to match the order the user is looking at, which is
            // this tab's own sort rather than the library's.
            let queue = displayedSongs.isEmpty ? sortedFavorites : displayedSongs
            player.play(song: song, in: queue, title: "喜爱")
        }
    }

    /// `favorites` in this tab's chosen order.
    private var sortedFavorites: [Song] {
        SongSorting.sortFavorites(favorites, by: resolvedSort)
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
        settings.gridDensity.minimumCellWidth
    }

    private var gridSpacing: CGFloat {
        settings.gridDensity.spacing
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
        // A picker reads best alphabetically, but still through the shared
        // comparator so the order is total and never flickers.
        return SongSorting.sort(source, by: LibrarySort.title)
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
