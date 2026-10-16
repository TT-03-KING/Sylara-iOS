import SwiftData
import SwiftUI

/// Picks which song's artwork represents a playlist.
///
/// Without a choice the cover is the most recently added song, which keeps the
/// playlist list feeling current but is not always what the user wants. Picking
/// one here pins it; 恢复自动封面 hands control back.
struct PlaylistCoverPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library

    let playlist: Playlist

    @State private var searchText = ""

    /// The playlist's own songs, alphabetically. A picker reads best sorted, and
    /// the shared comparator keeps the order total so rows never flicker.
    private var songs: [Song] {
        let ordered = SongSorting.sort(playlist.orderedSongs, by: LibrarySort.title)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return ordered }
        return ordered.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.artist.localizedCaseInsensitiveContains(query)
                || $0.album.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if playlist.orderedSongs.isEmpty {
                    EmptyStateView(
                        icon: "photo.on.rectangle",
                        title: "歌单还是空的",
                        message: "先添加歌曲，再从其中挑一首作为封面。",
                        compact: true
                    )
                } else if songs.isEmpty {
                    EmptyStateView(
                        icon: "magnifyingglass",
                        title: "暂无相关歌曲",
                        message: "换个搜索词试试呢~",
                        compact: true
                    )
                } else {
                    list
                }
            }
            .navigationTitle("选择封面")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索歌单中的歌曲")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if playlist.hasCustomCover {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("恢复自动") {
                            library.setPlaylistCover(nil, for: playlist)
                            library.notify("已恢复自动封面")
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    private var list: some View {
        List(songs) { song in
            let isCover = playlist.coverSong?.id == song.id
            Button {
                library.setPlaylistCover(song, for: playlist)
                library.notify("已设为歌单封面")
                dismiss()
            } label: {
                HStack(spacing: Sp.m) {
                    ArtworkView(song: song, cornerRadius: Rd.chip, maxSide: 220)
                        .frame(width: 48, height: 48)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title)
                            .font(Ty.rowTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\(song.displayArtist) · \(song.displayAlbum)")
                            .font(Ty.rowSubtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: Sp.xs)

                    if isCover {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("当前封面")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .listStyle(.plain)
    }
}
