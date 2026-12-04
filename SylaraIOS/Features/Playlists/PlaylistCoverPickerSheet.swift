import PhotosUI
import SwiftData
import SwiftUI

/// Picks which song's artwork represents a playlist.
///
/// Without a choice the cover is the most recently added song, which keeps the
/// playlist list feeling current but is not always what the user wants. Picking
/// one here pins it; 恢复自动封面 hands control back.
/// 也可以从相册挑一张照片：存成压缩 JPEG 挂在歌单上，优先级高于歌曲封面。
struct PlaylistCoverPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library

    let playlist: Playlist

    @State private var searchText = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var isImportingPhoto = false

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
            List {
                // 相册照片放在第一位：挑歌的列表再往下滚。
                Section {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("从相册选择", systemImage: "photo")
                            .foregroundStyle(.primary)
                    }
                    .disabled(isImportingPhoto)
                }

                Section("歌单中的歌曲") {
                    if playlist.orderedSongs.isEmpty {
                        Text("歌单还是空的：先添加歌曲，或从相册选一张照片。")
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                    } else if songs.isEmpty {
                        Text("暂无相关歌曲")
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(songs) { song in
                            songRow(song)
                        }
                    }
                }
            }
            .listStyle(.plain)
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
                            library.setPlaylistCoverPhoto(nil, for: playlist)
                            library.notify("已恢复自动封面")
                            dismiss()
                        }
                    }
                }
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                importPhoto(item)
            }
        }
    }

    private func songRow(_ song: Song) -> some View {
        let isCover = playlist.coverSong?.id == song.id && playlist.customCoverData == nil
        return Button {
            library.setPlaylistCoverPhoto(nil, for: playlist)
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

    /// 相册照片 → 压缩 JPEG（最长边 640px，够 116-300pt 的显示位）→ 存储。
    /// 原图可能有几 MB，直接塞进 SwiftData 的行会把备份和查询都拖慢。
    private func importPhoto(_ item: PhotosPickerItem) {
        isImportingPhoto = true
        Task { @MainActor in
            defer {
                isImportingPhoto = false
                photoItem = nil
            }
            do {
                let raw = try await item.loadTransferable(type: Data.self)
                guard let raw, let image = UIImage(data: raw) else {
                    library.errorPresentation = AppErrorPresentation(
                        title: "读取照片失败",
                        message: "这张图片无法读取，换一张试试。"
                    )
                    return
                }
                let stored = Self.compressedJPEG(image)
                library.setPlaylistCoverPhoto(stored, for: playlist)
                library.notify("已设为歌单封面")
                dismiss()
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "读取照片失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    private static func compressedJPEG(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 640
        let longest = max(image.size.width, image.size.height)
        let size: CGSize
        if longest > maxSide {
            let ratio = maxSide / longest
            size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        } else {
            size = image.size
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let scaled = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: 0.82)
    }
}
