import Observation
import SwiftUI

/// The state the shared long-press menu needs, owned by the list that shows it.
///
/// Sheets hang off the list rather than off the menu itself: a context menu is
/// dismissed before its action runs, and a sheet presented from inside one often
/// never appears at all.
/// Which sheet the menu asked for.
///
/// One enum rather than three separate `Bool`/optional states: three `.sheet`
/// modifiers stacked on the same view is the same trap as two `.fileImporter`s —
/// SwiftUI keeps a single presentation per view, so on some iOS versions only the
/// last one ever appears and the other menu entries look dead.
enum OnlineSheet: Identifiable {
    case onlinePlaylist([OnlineTrack])
    case localPlaylist([Song])
    case login

    var id: String {
        switch self {
        case .onlinePlaylist(let tracks):
            // 数组的连接串就是身份：多选加入时勾选集合变了，选择器就该重建。
            return "online-" + tracks.map(\.externalID).joined(separator: ",")
        case .localPlaylist(let songs):
            return "local-" + songs.map(\.id.uuidString).joined(separator: ",")
        case .login:
            return "login"
        }
    }
}

@Observable
final class OnlineTrackActions {
    /// The sheet currently being presented, if any.
    var sheet: OnlineSheet?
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
            .sheet(item: $actions.sheet) { sheet in
                switch sheet {
                case .onlinePlaylist(let tracks):
                    OnlinePlaylistPickerSheet(tracks: tracks)
                case .localPlaylist(let songs):
                    PlaylistPickerSheet(songs: songs)
                case .login:
                    OnlineLoginSheet()
                }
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
            // Inside 我喜欢的音乐 the destructive entry at the bottom already
            // says 取消喜欢; a second "取消收藏" on top would be the same verb
            // twice.
            if playlist?.isLikedSongs != true {
                Button {
                    if isLiked {
                        like(false)
                    } else {
                        like(true)
                    }
                } label: {
                    Label(
                        isLiked ? "取消收藏" : "收藏到我喜欢",
                        systemImage: isLiked ? "heart.slash" : "heart"
                    )
                }
            }
            Button {
                actions.sheet = .onlinePlaylist([track])
            } label: {
                Label("加入在线歌单", systemImage: "text.badge.plus")
            }
        } else {
            Button {
                actions.sheet = .login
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

    /// Whether this track is already in 我喜欢的音乐. Read from the library row,
    /// which is the same state every heart in the app shows.
    private var isLiked: Bool {
        library.isFavorite(track)
    }

    private func like(_ liked: Bool) {
        Task { @MainActor in
            await OnlinePlayback.setLiked(liked, track: track, service: online, library: library)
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
            actions.sheet = .localPlaylist([song])
        }
    }
}
