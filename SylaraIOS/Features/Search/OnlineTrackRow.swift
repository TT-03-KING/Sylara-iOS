import SwiftData
import SwiftUI
import UIKit

/// One online row, shared by search results, daily recommendations and playlist
/// tracks: the three places differ only in what the caller does on tap.
struct OnlineTrackRow: View {
    let track: OnlineTrack
    let isAdded: Bool
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: LayoutMetrics.songRowSpacing) {
            RemoteArtwork(url: track.artworkURL, side: LayoutMetrics.songRowArtworkSide)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(Ty.rowTitle)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(Ty.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Sp.s)
            if isAdded {
                Image(systemName: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("已在资料库中")
            }
            Text(track.durationText)
                .font(Ty.numeric)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, Sp.gutter)
        .padding(.vertical, Sp.s + 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(track.title)，\(track.displayArtist)")
        .accessibilityHint(isAdded ? "已在资料库中，轻点播放" : "轻点加入资料库并播放")
    }

    private var subtitle: String {
        track.displayAlbum == "未知专辑"
            ? track.displayArtist
            : "\(track.displayArtist) · \(track.displayAlbum)"
    }
}

/// A cover that only exists as a URL.
///
/// `ArtworkView` needs a `Song`, and a search result deliberately is not one: it
/// becomes a `Song` only if the user keeps it. `AsyncImage` is enough here — the
/// rows are transient and the CDN sends long-lived cache headers, so scrolling
/// back up does not re-download.
struct RemoteArtwork: View {
    let url: URL?
    let side: CGFloat
    var cornerRadius: CGFloat = Rd.chip

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .secondarySystemFill))
            .frame(width: side, height: side)
            .overlay { RemoteImage(url: url) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// The same cover, sized by its container and kept square.
///
/// Used by the card grids, where the column decides the width and a fixed side
/// would either overflow a narrow phone or float in the middle of a wide iPad.
struct RemoteArtworkFill: View {
    let url: URL?
    var cornerRadius: CGFloat = Rd.card
    var symbolSize: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color(uiColor: .secondarySystemFill))
            .aspectRatio(1, contentMode: .fit)
            .overlay { RemoteImage(url: url, symbolSize: symbolSize) }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Decoded remote covers, kept for the session.
///
/// `AsyncImage` restarts its load every time the view is rebuilt, so scrolling a
/// grid back up or re-entering the tab drew the placeholder for a frame even
/// though the bytes were already cached by URLSession. Holding the decoded image
/// here makes the first frame after a rebuild the real one.
@MainActor
enum RemoteImageStore {
    private static let cache = NSCache<NSURL, UIImage>()

    static func cached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    static func load(_ url: URL?) async -> UIImage? {
        guard let url else { return nil }
        if let cached = cached(url) { return cached }
        guard let data = try? await URLSession.shared.data(from: url).0,
              let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

/// Remote image with a music-note placeholder, shared by the two shapes above.
struct RemoteImage: View {
    let url: URL?
    var symbolSize: CGFloat = 16

    @State private var image: UIImage?

    private var shown: UIImage? {
        if let image { return image }
        guard let url else { return nil }
        return RemoteImageStore.cached(url)
    }

    var body: some View {
        Group {
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFill()
            } else if url != nil {
                placeholder
                    .task(id: url) {
                        image = await RemoteImageStore.load(url)
                    }
            } else {
                placeholder
            }
        }
        // A recycled row must not draw the previous cover while the new one
        // loads; the placeholder is the honest frame there.
        .onChange(of: url) { _, _ in image = nil }
    }

    private var placeholder: some View {
        Image(systemName: "music.note")
            .font(.system(size: symbolSize))
            .foregroundStyle(.secondary)
    }
}

/// Turns provider rows into library songs, in one place.
///
/// Both screens that can start playback need the same three steps: reuse the row
/// that already exists, add the ones that do not, and answer in the provider's
/// order. Duplicating that is how two screens end up deduping differently — one
/// of them silently queueing only the rows it just created.
@MainActor
enum OnlinePlayback {
    /// Resolves provider rows into library rows, inserting what is missing.
    ///
    /// `fetchArtwork` decides whether covers are downloaded here. Queueing a
    /// long playlist must not fire one image request per track before the first
    /// note plays; a song's cover arrives when it starts playing instead.
    static func resolve(
        _ tracks: [OnlineTrack],
        service: OnlineMusicService,
        library: LibraryStore,
        existing: [Song],
        fetchArtwork: Bool = true,
        announce: Bool = false
    ) async -> [Song] {
        guard !tracks.isEmpty else { return [] }
        let wanted = Set(tracks.map(\.externalID))
        var byExternalID: [String: Song] = [:]
        for song in existing where song.source == .online {
            if let externalID = song.externalID, wanted.contains(externalID) {
                byExternalID[externalID] = song
            }
        }

        let missing = tracks.filter { byExternalID[$0.externalID] == nil }
        if !missing.isEmpty {
            let added = await library.addOnlineSongs(
                missing,
                announce: announce,
                fetchArtwork: fetchArtwork
            ) { track in
                await service.artworkData(for: track)
            }
            for song in added {
                if let externalID = song.externalID {
                    byExternalID[externalID] = song
                }
            }
        }

        // Rows created before the cover address was stored have no way to fetch
        // their picture later, so the address is filled in whenever a track
        // happens to pass by. Cheap: a nil check per row.
        var pendingArtworkWrites = false
        for track in tracks {
            guard let url = track.artworkURL?.absoluteString,
                  let song = byExternalID[track.externalID] else { continue }
            if song.onlineArtworkURL == nil {
                song.onlineArtworkURL = url
                pendingArtworkWrites = true
            }
        }
        if fetchArtwork {
            // Written without saving, then committed once: a row-per-save loop
            // wrote the whole store for every cover.
            for track in tracks {
                guard track.artworkURL != nil,
                      let song = byExternalID[track.externalID],
                      song.artworkData == nil else { continue }
                if let data = await service.artworkData(for: track) {
                    library.storeArtwork(data, for: song, save: false)
                    pendingArtworkWrites = true
                }
            }
        }
        if pendingArtworkWrites {
            library.persistArtworkChanges()
        }

        // Provider order, not insertion order: the queue a user gets from a
        // playlist must be in the playlist's order.
        return tracks.compactMap { byExternalID[$0.externalID] }
    }

    /// Fills the queue's covers in the background.
    ///
    /// Playback has already started, so this is pure polish — but without it the
    /// queue sheet and the previous/next artwork stayed empty for every song but
    /// the one that was tapped, because only a starting song fetched its own
    /// picture. The budget keeps a 200-track playlist from firing 200 requests.
    private static func prefetchCovers(
        for queue: [Song],
        service: OnlineMusicService,
        library: LibraryStore
    ) {
        let pending = queue.filter {
            $0.source == .online && $0.artworkData == nil && $0.onlineArtworkURL != nil
        }
        guard !pending.isEmpty else { return }
        Task { @MainActor in
            var written = false
            for song in pending.prefix(30) {
                guard !song.isDeleted,
                      let raw = song.onlineArtworkURL,
                      let url = URL(string: raw) else { continue }
                guard let data = await service.artworkData(forURL: url) else { continue }
                library.storeArtwork(data, for: song, save: false)
                written = true
            }
            if written {
                library.persistArtworkChanges()
            }
        }
    }

    /// Likes or unlikes a track, reporting the outcome.
    ///
    /// 我喜欢的音乐 cannot be written to through the playlist route at all, so
    /// this is the only path that can put a song into it — which is why the
    /// menu item exists in every online list rather than only in the picker.
    static func setLiked(
        _ liked: Bool,
        track: OnlineTrack,
        service: OnlineMusicService,
        library: LibraryStore
    ) async {
        do {
            try await service.setLiked(liked, track: track)
            library.notify(liked ? "已收藏到「我喜欢的音乐」" : "已取消收藏")
        } catch {
            library.errorPresentation = AppErrorPresentation(
                title: liked ? "收藏失败" : "取消收藏失败",
                message: error.localizedDescription
            )
        }
    }

    /// Starts one track with the whole list as the queue.
    ///
    /// Tapping a row used to play exactly that row, so the queue held one song
    /// and "next" did nothing. Everything visible in the list belongs in the
    /// queue, in the order it is shown.
    ///
    /// Nothing here waits for a network response. It used to: the tapped song's
    /// cover was downloaded before playback began, while a single global "busy"
    /// flag made every other tap do nothing. On a slow cover CDN that flag stayed
    /// set for up to a minute, which is exactly "I tapped a song and then nothing
    /// was clickable". The cover now arrives while the song plays.
    static func play(
        _ track: OnlineTrack,
        from tracks: [OnlineTrack],
        title: String,
        service: OnlineMusicService,
        library: LibraryStore,
        player: AudioPlayerService,
        existing: [Song]
    ) async {
        let queueTracks = tracks.contains(where: { $0.externalID == track.externalID })
            ? tracks
            : [track]
        let queue = await resolve(
            queueTracks,
            service: service,
            library: library,
            existing: existing,
            fetchArtwork: false
        )
        if let index = queue.firstIndex(where: { $0.externalID == track.externalID }) {
            player.play(song: queue[index], in: queue, title: title)
            prefetchCovers(for: queue, service: service, library: library)
            return
        }

        // The track was not resolved, which happens when a local copy of the
        // same recording already exists: the store skips the online row on
        // purpose so the song is not listed twice. Playing that copy is what the
        // user meant — the alternative, which is what used to happen, was to do
        // nothing at all with no message.
        if let local = existing.first(where: {
            $0.title == track.title
                && $0.artist == track.displayArtist
                && abs($0.duration - track.duration) < 2
        }) {
            AppLog.log("Online track matched a local copy; playing that instead: \(track.title)")
            player.play(song: local, in: [local] + queue, title: title)
            return
        }
        AppLog.log("Online track could not be resolved, nothing played: \(track.title)")
        library.errorPresentation = AppErrorPresentation(
            title: "无法播放这首歌",
            message: "这首歌暂时没有进入播放队列，请稍后重试。"
        )
    }
}
