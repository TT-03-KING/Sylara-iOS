import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Which sheet the library tab is presenting.
///
/// One enum driving a single `.sheet(item:)` instead of several `Bool` states
/// with several `.sheet` modifiers: stacked sheet modifiers on the same view
/// are undefined behaviour — on some iOS builds only the last one ever
/// presents, which reads to the user as "this button does nothing". The same
/// pattern as `OnlineSheet` in the online tab.
private enum LibrarySheet: Identifiable {
    case audioImporter
    case playlistPicker([Song])
    case lyrics(Song)

    var id: String {
        switch self {
        case .audioImporter:
            return "audioImporter"
        case .playlistPicker(let songs):
            return "playlistPicker-\(songs.map(\.id))"
        case .lyrics(let song):
            return "lyrics-\(song.id.uuidString)"
        }
    }
}

struct LibraryView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var allSongs: [Song]

    /// The 音乐 tab is the local library only.
    ///
    /// Online songs used to appear here the moment they were played, so the
    /// list grew by one row every time the user previewed something from the
    /// online tab. They are streamed, not collected: the rows still exist so
    /// that favourites and playlists can hold them, but browsing local music
    /// must not include them.
    private var songs: [Song] {
        allSongs.filter { $0.source != .online }
    }

    @State private var searchText = ""
    @AppStorage("sylara.ios.libraryViewStyle") private var viewStyle: LibraryViewStyle = .grid
    @State private var sheet: LibrarySheet?
    @State private var isSelecting = false
    @State private var selectedIDs = Set<UUID>()
    @State private var showsDeleteConfirmation = false

    /// The rendered order, recomputed only when one of its real inputs changes.
    ///
    /// This used to be a computed property, so every redraw re-filtered and
    /// re-sorted the whole library. The player publishes a time update five
    /// times a second, which meant a full sort of the library at that rate for
    /// as long as a song was playing.
    @State private var displayedSongs: [Song] = []

    /// 曲库首页头部的两个横向卡片列。缓存成状态而不是每次 body 重算：
    /// 播放中的歌曲每 0.2 s 发一次进度更新，头部若内联排序整个曲库，
    /// 播放期间就会以那个频率全量排序。
    @State private var recentlyPlayed: [Song] = []
    @State private var recentlyAdded: [Song] = []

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
                    action: { sheet = .audioImporter }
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
                        sheet = .audioImporter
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
        // 浮层而不是 safeAreaInset：见 FavoritesView 里的说明。条子的留边和
        // 播放条完全一致，所以它总是稳稳压在播放条上方。
        .overlay(alignment: .bottom) {
            if isSelecting {
                SelectionActionBar(
                    count: selectedIDs.count,
                    actions: [
                        SelectionAction(title: "喜爱", icon: "heart") {
                            library.setFavorite(selectedSongs, favorite: true)
                        },
                        SelectionAction(title: "本地歌单", icon: "music.note.list") {
                            sheet = .playlistPicker(selectedSongs)
                        },
                        SelectionAction(title: "删除", icon: "trash") {
                            showsDeleteConfirmation = true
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
            case .audioImporter:
                AudioDocumentPicker(
                    onSelect: { urls in
                        sheet = nil
                        // Only the store is captured: reaching through the view here
                        // would pull `Song` (not `Sendable`) into the task.
                        Task {
                            await library.importPickedFiles(urls)
                        }
                    },
                    onCancel: {
                        sheet = nil
                    }
                )
                .ignoresSafeArea()
            case .playlistPicker(let songs):
                PlaylistPickerSheet(songs: songs)
            case .lyrics(let song):
                LyricsImportSheet(song: song)
            }
        }
        .alert(
            "移除所选歌曲？",
            isPresented: $showsDeleteConfirmation
        ) {
            Button("移除 \(selectedIDs.count) 首歌曲", role: .destructive) {
                // Captured before the selection is cleared below.
                let songs = selectedSongs
                let removedFiles = songs.filter(\.ownsAudioFile).count
                player.handleDeletedSongs(songs)
                library.deleteSongs(songs)
                selectedIDs.removeAll()
                isSelecting = false
                library.notify(
                    Self.removalSummary(count: songs.count, files: removedFiles)
                )
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(selectedRemovalExplanation)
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
        .onAppear {
            refreshDisplayedSongs()
            refreshRecents()
        }
        .onChange(of: searchText) { _, _ in refreshDisplayedSongs() }
        .onChange(of: settings.librarySort) { _, _ in refreshDisplayedSongs() }
        .onChange(of: songs.count) { _, _ in refreshDisplayedSongs() }
        // The store bumps this whenever a value that takes part in the sort
        // changes — a repaired tag, a backfilled timestamp — so the cached order
        // is rebuilt without re-sorting on every redraw.
        .onChange(of: library.sortRevision) { _, _ in
            refreshDisplayedSongs()
            refreshRecents()
        }
        // 切歌时 lastPlayedAt 变化，继续收听的顺序跟着走。
        .onChange(of: player.currentSong?.id) { _, _ in refreshRecents() }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 曲库首页头部

    /// 内容驱动的首页头部：继续收听 + 最近添加。
    ///
    /// 数据全部来自本地库已有的字段（`lastPlayedAt` / `dateAdded`），没有任何
    /// 新请求。打开 App 第一眼是封面卡片而不是文件列表。搜索时整块让位，
    /// 不和结果列表抢屏幕。
    @ViewBuilder
    private var libraryHeader: some View {
        if !recentlyPlayed.isEmpty || !recentlyAdded.isEmpty {
            VStack(alignment: .leading, spacing: Sp.m) {
                if !recentlyPlayed.isEmpty {
                    headerSection(title: "继续收听", songs: recentlyPlayed)
                }
                if !recentlyAdded.isEmpty {
                    headerSection(title: "最近添加", songs: recentlyAdded)
                }
            }
            .padding(.top, Sp.m)
            .padding(.bottom, Sp.s)
        }
    }

    private func headerSection(title: String, songs: [Song]) -> some View {
        VStack(alignment: .leading, spacing: Sp.s) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, Sp.gutter)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(songs) { song in
                        headerCard(song, queueTitle: title)
                    }
                }
                .padding(.horizontal, Sp.gutter)
            }
        }
    }

    /// 一张头部卡片。固定 116 pt 宽的方形封面 + 单行标题/歌手，横向滑动。
    private func headerCard(_ song: Song, queueTitle: String) -> some View {
        let queue = queueTitle == "继续收听" ? recentlyPlayed : recentlyAdded
        return VStack(alignment: .leading, spacing: 5) {
            ArtworkView(
                song: song,
                cornerRadius: CGFloat(settings.artworkCornerRadius),
                maxSide: 220
            )
            .frame(width: 116, height: 116)
            Text(song.title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
            Text(song.artist)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 116)
        .contentShape(Rectangle())
        .onTapGesture {
            player.play(song: song, in: queue, title: queueTitle)
            Self.endSearchEditing()
        }
    }

    /// 重算两个头部列表。只在输入（曲库、排序版本、当前歌）变化时调用。
    private func refreshRecents() {
        let local = songs
        let played = local
            .filter { $0.lastPlayedAt != nil }
            .sorted {
                ($0.lastPlayedAt ?? .distantPast) > ($1.lastPlayedAt ?? .distantPast)
            }
            .prefix(8)
        let added = local
            .sorted { $0.dateAdded > $1.dateAdded }
            .prefix(12)
        if played.map(\.id) != recentlyPlayed.map(\.id) {
            recentlyPlayed = Array(played)
        }
        if added.map(\.id) != recentlyAdded.map(\.id) {
            recentlyAdded = Array(added)
        }
    }

    /// Explains the confirmation for a mixed selection.
    ///
    /// A selection can hold both kinds of song, and only one of them loses audio,
    /// so the message names the split instead of promising a deletion that does
    /// not apply to the whole selection. The all-one-kind cases reuse the model's
    /// own wording so the menu and the dialog cannot drift apart.
    private var selectedRemovalExplanation: String {
        let files = selectedSongs.filter(\.ownsAudioFile)
        let references = selectedSongs.count - files.count
        if files.isEmpty {
            return "只移除 Sylara 中的记录，不会删除系统音乐库里的原文件。"
        }
        if references == 0 {
            return "同时从 Sylara 的沙盒中删除这些音频文件。"
        }
        return "\(files.count) 首会连同音频文件一起删除；其余 \(references) 首只移除 Sylara 中的记录，系统音乐库里的原文件会保留。"
    }

    /// Confirms what was actually removed, naming the split when it is mixed.
    private static func removalSummary(count: Int, files: Int) -> String {
        guard count > 0 else { return "没有移除任何歌曲" }
        // `files == 0` is checked before `files < count` so a selection made
        // entirely of references is not reported as "0 首的原文件已被删除".
        guard files > 0 else { return "已移除 \(count) 首歌曲，原文件仍在系统音乐库" }
        guard files < count else { return "已移除 \(count) 首歌曲" }
        return "已移除 \(count) 首歌曲，其中 \(files) 首的音频文件已删除"
    }

    @ViewBuilder
    private var songContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                if !isSearching {
                    libraryHeader
                }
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
        if isSelecting {
            inset += LayoutMetrics.miniPlayerHeight + Sp.m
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
            sheet = .playlistPicker([song])
        } label: {
            Label("加入歌单", systemImage: "text.badge.plus")
        }
        Button {
            sheet = .lyrics(song)
        } label: {
            Label("导入歌词", systemImage: "captions.bubble")
        }
        Divider()
        Button(role: .destructive) {
            player.handleDeletedSongs([song])
            library.deleteSongs([song])
            // Confirm what happened, since the effect differs by source and one
            // of the two cases leaves the audio on the device.
            library.notify(
                song.ownsAudioFile
                    ? "已从 Sylara 删除《\(song.title)》"
                    : "已从 Sylara 移除《\(song.title)》，原文件仍在系统音乐库"
            )
        } label: {
            Label(song.removalActionTitle, systemImage: "trash")
        }
        // The destination differs by source, so the consequence is announced too
        // rather than left to the label alone.
        .accessibilityHint(song.removalExplanation)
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
