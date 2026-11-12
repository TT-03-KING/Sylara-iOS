import Observation
import SwiftUI

/// The state the shared long-press menu needs, owned by the list that shows it.
///
/// Sheets hang off the list rather than off the menu itself: a context menu is
/// dismissed before its action runs, and a sheet presented from inside one often
/// never appears at all.
@Observable
final class OnlineTrackActions {
    /// The track whose "加入在线歌单" was tapped.
    var onlinePickerTarget: OnlineTrack?
    /// The library row whose "加入本地歌单" was tapped.
    ///
    /// A `Bool` + optional pair rather than `.sheet(item:)`: a SwiftData model
    /// carries two `Identifiable` conformances (its own `id` and the one
    /// `PersistentModel` supplies), which makes the `item:` overload ambiguous.
    /// The rest of the app avoids it for the same reason.
    var localPlaylistSong: Song?
    var showsLocalPlaylist = false
    var showsLogin = false
    /// One resolution at a time — tapping two rows quickly would otherwise
    /// insert the same song twice.
    var isResolving = false
}

extension View {
    /// Attaches the sheets `OnlineTrackMenuItems` asks for.
    func onlineTrackSheets(_ actions: OnlineTrackActions) -> some View {
        modifier(OnlineTrackSheetModifier(actions: actions))
    }
}

private struct OnlineTrackSheetModifier: ViewModifier {
    @Bindable var actions: OnlineTrackActions

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.onlinePickerTarget) { track in
                OnlinePlaylistPickerSheet(track: track)
            }
            .sheet(isPresented: $actions.showsLocalPlaylist) {
                if let song = actions.localPlaylistSong {
                    PlaylistPickerSheet(songs: [song])
                }
            }
            .sheet(isPresented: $actions.showsLogin) {
                OnlineLoginSheet()
            }
    }
}

/// The long-press menu shared by every online list.
///
/// Labels are kept short on purpose. The system sizes a context menu to its
/// content, and "收藏到「我喜欢的音乐」" was wide enough to wrap onto two lines in a
/// narrow bubble that did not line up with anything.
struct OnlineTrackMenuItems: View {
    let track: OnlineTrack
    /// Set when the row is inside a playlist, so the destructive entries can
    /// offer the right action.
    var playlist: NeteasePlaylist?
    let actions: OnlineTrackActions
    var onRemove: (() -> Void)?
    var onUnlike: (() -> Void)?

    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library

    var body: some View {
        if online.session.isLoggedIn {
            Button {
                like()
            } label: {
                Label("收藏到我喜欢", systemImage: "heart")
            }
            Button {
                actions.onlinePickerTarget = track
            } label: {
                Label("加入在线歌单", systemImage: "text.badge.plus")
            }
        } else {
            Button {
                actions.showsLogin = true
            } label: {
                Label("登录后可收藏", systemImage: "person.crop.circle")
            }
        }

        Button {
            addToLocalPlaylist()
        } label: {
            Label("加入本地歌单", systemImage: "music.note.list")
        }

        if let playlist, playlist.supportsTrackEditing {
            Divider()
            Button(role: .destructive) {
                onRemove?()
            } label: {
                Label("从歌单移除", systemImage: "minus.circle")
            }
        }

        if playlist?.isLikedSongs == true {
            Divider()
            // The liked list has no ordinary track route, so removing from it is
            // an un-like rather than a playlist edit.
            Button(role: .destructive) {
                onUnlike?()
            } label: {
                Label("取消喜欢", systemImage: "heart.slash")
            }
        }
    }

    private func like() {
        Task { @MainActor in
            await OnlinePlayback.setLiked(true, track: track, service: online, library: library)
        }
    }

    /// Puts the song in the library first — a local playlist can only hold rows —
    /// then lets the user pick which playlist. The cover is not needed for that
    /// decision, so it is left to arrive later.
    private func addToLocalPlaylist() {
        guard !actions.isResolving else { return }
        actions.isResolving = true
        Task { @MainActor in
            defer { actions.isResolving = false }
            let existing = (try? library.fetchSongs()) ?? []
            let resolved = await OnlinePlayback.resolve(
                [track],
                service: online,
                library: library,
                existing: existing,
                fetchArtwork: false
            )
            guard let song = resolved.first else {
                library.errorPresentation = AppErrorPresentation(
                    title: "加入歌单失败",
                    message: "这首歌暂时无法加入歌单，请稍后重试。"
                )
                return
            }
            actions.localPlaylistSong = song
            actions.showsLocalPlaylist = true
        }
    }
}
