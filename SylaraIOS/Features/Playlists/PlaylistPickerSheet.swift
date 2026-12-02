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
                        let alreadyThere = containsAll(playlist)
                        Button {
                            guard !alreadyThere else { return }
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
                                    Text(alreadyThere ? "已在歌单中" : "\(playlist.items.count) 首歌曲")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if alreadyThere {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        // A playlist that already holds every chosen song is not
                        // an option; saying so is better than letting the tap
                        // end in "这些歌曲已经在歌单中".
                        .disabled(alreadyThere)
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

    /// True when every song being added is already in this playlist.
    private func containsAll(_ playlist: Playlist) -> Bool {
        let wanted = Set(songs.map(\.id))
        guard !wanted.isEmpty else { return false }
        let present = Set(playlist.items.compactMap { $0.song?.id })
        return wanted.isSubset(of: present)
    }
}
