import Observation
import SwiftUI

/// 在线列表的多选状态。每个列表页持有一个实例。
///
/// `tracks` 保留选择顺序：批量加入歌单时，歌单里的顺序应当跟用户点的顺序一致，
/// 而不是列表顺序——用户勾选的顺序就是他们的意图。
@Observable
@MainActor
final class OnlineTrackSelection {
    var isActive = false
    private(set) var tracks: [OnlineTrack] = []
    private var seen = Set<String>()

    var count: Int { tracks.count }
    var isEmpty: Bool { tracks.isEmpty }

    private func key(_ track: OnlineTrack) -> String {
        track.providerID + ":" + track.externalID
    }

    func contains(_ track: OnlineTrack) -> Bool {
        seen.contains(key(track))
    }

    func toggle(_ track: OnlineTrack) {
        let trackKey = key(track)
        if seen.contains(trackKey) {
            seen.remove(trackKey)
            tracks.removeAll { key($0) == trackKey }
        } else {
            seen.insert(trackKey)
            tracks.append(track)
        }
    }

    /// 全选 / 清空本列表。保留已有顺序：先加入的仍在前面。
    func setAll(_ candidates: [OnlineTrack], selected: Bool) {
        if selected {
            for track in candidates where !seen.contains(key(track)) {
                seen.insert(key(track))
                tracks.append(track)
            }
        } else {
            tracks.removeAll { seen.contains(key($0)) }
            seen.removeAll()
        }
    }

    /// 退出多选并清空。
    func end() {
        isActive = false
        reset()
    }

    private func reset() {
        tracks = []
        seen = []
    }
}

/// 批量落库与批量写账号的公共实现。
///
/// 三个列表页的按钮最终都走到这里：入库用统一的解析器（去重、顺序、封面策略
/// 与播放时一致），在线喜欢逐条写（喜欢接口没有批量形态），在线歌单一次批量写。
@MainActor
enum OnlineBatchAdd {
    /// 解析成资料库行。加入本地歌单/我喜欢都要先有行。
    static func resolve(
        _ tracks: [OnlineTrack],
        online: OnlineMusicService,
        library: LibraryStore
    ) async -> [Song] {
        let existing = (try? library.fetchSongs()) ?? []
        return await OnlinePlayback.resolve(
            tracks,
            service: online,
            library: library,
            existing: existing,
            fetchArtwork: false,
            announce: false
        )
    }

    /// 写在线喜欢。逐条提交，失败的跳过并计数。
    @discardableResult
    static func liked(
        _ tracks: [OnlineTrack],
        online: OnlineMusicService,
        library: LibraryStore
    ) async -> Int {
        var done = 0
        for track in tracks {
            do {
                try await online.setLiked(true, track: track)
                library.applyOnlineLike(true, externalID: track.externalID)
                done += 1
            } catch {
                AppLog.log("Batch like failed for \(track.externalID): \(error.localizedDescription)")
                online.queuePendingLike(externalID: track.externalID, liked: true)
            }
            await Task.yield()
        }
        if done > 0 {
            library.notify("已收藏 \(done) 首到「我喜欢的音乐」")
        } else {
            library.notify("收藏失败，请稍后再试")
        }
        return done
    }

    /// 批量加入在线歌单。一次请求写整批，失败再整批报错。
    static func onlinePlaylist(
        _ tracks: [OnlineTrack],
        to playlist: NeteasePlaylist,
        online: OnlineMusicService,
        library: LibraryStore
    ) async {
        do {
            try await online.addToPlaylist(playlist, tracks: tracks)
            library.notify("已加入《\(playlist.displayName)》 \(tracks.count) 首")
        } catch {
            library.errorPresentation = AppErrorPresentation(
                title: "加入歌单失败",
                message: error.localizedDescription
            )
        }
    }
}

/// 多选模式下的行容器：左侧给出勾选圆点，收起时与普通行完全一致。
struct OnlineSelectableRow<Content: View>: View {
    let active: Bool
    let selected: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: Sp.s) {
            if active {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 24)
                    .accessibilityLabel(selected ? "已选中" : "未选中")
            }
            content()
        }
    }
}
