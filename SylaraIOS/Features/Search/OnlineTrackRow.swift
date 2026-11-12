import SwiftData
import SwiftUI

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
            .overlay {
                if let url {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            placeholder
                        }
                    }
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var placeholder: some View {
        Image(systemName: "music.note")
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
    static func resolve(
        _ tracks: [OnlineTrack],
        service: OnlineMusicService,
        library: LibraryStore,
        existing: [Song]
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
            let added = await library.addOnlineSongs(missing) { track in
                await service.artworkData(for: track)
            }
            for song in added {
                if let externalID = song.externalID {
                    byExternalID[externalID] = song
                }
            }
        }
        // Provider order, not insertion order: the queue a user gets from a
        // playlist must be in the playlist's order.
        return tracks.compactMap { byExternalID[$0.externalID] }
    }
}
