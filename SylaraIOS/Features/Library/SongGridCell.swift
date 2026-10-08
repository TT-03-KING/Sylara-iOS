import SwiftUI

struct SongGridCell: View {
    let song: Song
    var isSelecting = false
    var isSelected = false
    var isCurrent = false
    var isPlaying = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                ArtworkView(song: song)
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
                } else if isCurrent {
                    Image(systemName: isPlaying ? "waveform" : "pause.fill")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(Color.accentColor, in: Circle())
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isCurrent ? Color.accentColor : Color.clear, lineWidth: 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(song.displayArtist)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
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

            ArtworkView(song: song, cornerRadius: 10)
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
            if isCurrent {
                Image(systemName: isPlaying ? "waveform" : "pause.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.accentColor)
            }
            Text(song.durationText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}
