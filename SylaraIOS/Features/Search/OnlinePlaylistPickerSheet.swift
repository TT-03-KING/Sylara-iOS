import SwiftUI

/// Picks which of the account's own playlists a track should be added to.
///
/// Only playlists the account created are listed: a collected playlist belongs
/// to someone else, and offering it here would produce a request that fails
/// after the user has already committed to it.
struct OnlinePlaylistPickerSheet: View {
    let track: OnlineTrack

    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library

    @State private var isWorking = false
    @State private var errorMessage: String?

    private var writablePlaylists: [NeteasePlaylist] {
        online.myPlaylists.filter(\.isOwned)
    }

    var body: some View {
        NavigationStack {
            Group {
                if writablePlaylists.isEmpty {
                    EmptyStateView(
                        icon: "text.badge.plus",
                        title: "没有可添加的歌单",
                        message: "只有自己创建的歌单才能添加歌曲。",
                        compact: true
                    )
                } else {
                    List(writablePlaylists) { playlist in
                        Button {
                            add(to: playlist)
                        } label: {
                            HStack(spacing: Sp.m) {
                                RemoteArtwork(url: playlist.coverURL, side: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.displayName)
                                        .font(Ty.rowTitle)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(playlist.trackCount) 首")
                                        .font(Ty.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .disabled(isWorking)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("加入歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay {
                if isWorking {
                    ProgressView()
                        .padding(Sp.l)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.card))
                }
            }
            .alert(
                "加入失败",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func add(to playlist: NeteasePlaylist) {
        guard !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                try await online.addToPlaylist(playlist, tracks: [track])
                library.notify("已加入《\(playlist.displayName)》")
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
