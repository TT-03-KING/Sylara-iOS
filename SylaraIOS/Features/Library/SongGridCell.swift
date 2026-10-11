import SwiftUI

struct SongGridCell: View {
    let song: Song
    var isSelecting = false
    var isSelected = false
    var isCurrent = false
    var isPlaying = false

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            ZStack(alignment: .topLeading) {
                ArtworkView(song: song)
                    .overlay {
                        if isCurrent {
                            NowPlayingBarsView(isPlaying: isPlaying)
                        }
                    }
                if isSelecting {
                    SelectionCheckmark(isSelected: isSelected)
                        .padding(8)
                }
                if song.isUnavailable {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 12, weight: .bold))
                        .padding(7)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }

            VStack(alignment: .center, spacing: 3) {
                Text(song.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                Text(song.displayArtist)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
    }
}

struct SongListRow: View {
    let song: Song
    var isSelecting = false
    var isSelected = false
    var isCurrent = false
    var isPlaying = false

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                SelectionCheckmark(isSelected: isSelected)
            }

            ZStack {
                ArtworkView(song: song, cornerRadius: 10)
                if isCurrent {
                    NowPlayingBarsView(isPlaying: isPlaying)
                }
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text("\(song.displayArtist) · \(song.displayAlbum)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if song.isFavorite {
                Image(systemName: "heart.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.pink)
            }
            Text(song.durationText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

struct NowPlayingBarsView: View {
    let isPlaying: Bool
    private let barCount = 4

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<barCount, id: \.self) { index in
                    Capsule()
                        .fill(.white)
                        .frame(width: 2, height: barHeight(index: index, time: time))
                }
            }
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            .allowsHitTesting(false)
        }
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        guard isPlaying else {
            return CGFloat([4, 7, 5, 8][index])
        }
        let wave = (sin(time * 5.2 + Double(index) * 1.13) + 1) / 2
        return 4 + CGFloat(wave) * 6
    }
}
