import SwiftData
import SwiftUI

struct PlaylistPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Query(sort: \Playlist.updatedAt, order: .reverse) private var playlists: [Playlist]

    let songs: [Song]
    @State private var showsCreatePlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        NavigationStack {
            List {
                Button {
                    showsCreatePlaylist = true
                } label: {
                    Label("新建歌单", systemImage: "plus.circle")
                }

                if playlists.isEmpty {
                    Text("还没有歌单")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(playlists) { playlist in
                        Button {
                            library.addSongs(songs, to: playlist)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                ArtworkView(song: playlist.coverSong, cornerRadius: 9)
                                    .frame(width: 46, height: 46)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text("\(playlist.items.count) 首歌曲")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("加入歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .alert("新建歌单", isPresented: $showsCreatePlaylist) {
                TextField("歌单名称", text: $newPlaylistName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    if let playlist = library.createPlaylist(named: newPlaylistName) {
                        library.addSongs(songs, to: playlist)
                        newPlaylistName = ""
                        dismiss()
                    }
                }
            }
        }
    }
}
