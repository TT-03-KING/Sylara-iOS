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
    /// One preparation at a time; see `play`. MainActor-isolated, so a plain
    /// static needs no lock.
    private static var isPreparing = false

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
            let added = await library.addOnlineSongs(missing, announce: announce) { track in
                // Queueing a long playlist must not fire one image download per
                // track before the first note plays; the caller decides.
                guard fetchArtwork else { return nil }
                return await service.artworkData(for: track)
            }
            for song in added {
                if let externalID = song.externalID {
                    byExternalID[externalID] = song
                }
            }
        }

        // Rows that already existed but were stored without a cover — everything
        // added before the search route's covers were being filled in — get one
        // here. Skipped entirely when the caller is queueing rather than
        // browsing.
        if fetchArtwork {
            for track in tracks {
                guard track.artworkURL != nil,
                      let song = byExternalID[track.externalID],
                      song.artworkData == nil else { continue }
                if let data = await service.artworkData(for: track) {
                    library.storeArtwork(data, for: song)
                }
            }
        }

        // Provider order, not insertion order: the queue a user gets from a
        // playlist must be in the playlist's order.
        return tracks.compactMap { byExternalID[$0.externalID] }
    }

    /// Starts one track with the whole list as the queue.
    ///
    /// Tapping a row used to play exactly that row, so the queue held one song
    /// and "next" did nothing. Everything visible in the list belongs in the
    /// queue, in the order it is shown.
    static func play(
        _ track: OnlineTrack,
        from tracks: [OnlineTrack],
        title: String,
        service: OnlineMusicService,
        library: LibraryStore,
        player: AudioPlayerService,
        existing: [Song]
    ) async {
        // Two rapid taps used to run two preparations at once; both saw the
        // same "not in the library yet" snapshot and inserted the same song
        // twice, because SwiftData's unique constraint is on the row id, not on
        // the provider id.
        guard !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }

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
        guard let index = queue.firstIndex(where: { $0.externalID == track.externalID }) else {
            return
        }
        // Only the song that actually starts needs its cover immediately; the
        // rest pick theirs up as they begin playing.
        if queue[index].artworkData == nil,
           let data = await service.artworkData(for: track) {
            library.storeArtwork(data, for: queue[index])
        }
        player.play(song: queue[index], in: queue, title: title)
    }
}
