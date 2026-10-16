import SwiftUI

struct SongGridCell: View {
    let song: Song
    var isSelecting = false
    var isSelected = false
    var isCurrent = false
    var isPlaying = false
    /// Corner radius for the cover. Threaded from the user's setting: the
    /// "封面圆角" slider wrote `artworkCornerRadius` but nothing ever read it, so
    /// dragging it had no effect anywhere in the app.
    var cornerRadius: CGFloat = Rd.card

    var body: some View {
        VStack(alignment: .center, spacing: Sp.s) {
            ZStack(alignment: .topLeading) {
                ArtworkView(song: song, cornerRadius: cornerRadius)
                    .overlay {
                        if isCurrent {
                            NowPlayingBarsView(isPlaying: isPlaying)
                        }
                    }
                if isSelecting {
                    SelectionCheckmark(isSelected: isSelected)
                        .padding(Sp.s)
                }
                if song.isUnavailable {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 12, weight: .bold))
                        .padding(7)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(Sp.s)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }

            VStack(alignment: .center, spacing: 3) {
                Text(song.title)
                    .font(Ty.rowTitle)
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                Text(song.displayArtist)
                    .font(Ty.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Sp.xxs)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(song.title)，\(song.displayArtist)")
    }
}

struct SongListRow: View {
    let song: Song
    var isSelecting = false
    var isSelected = false
    var isCurrent = false
    var isPlaying = false

    var body: some View {
        HStack(spacing: LayoutMetrics.songRowSpacing) {
            if isSelecting {
                SelectionCheckmark(isSelected: isSelected)
            }

            ZStack {
                ArtworkView(song: song, cornerRadius: Rd.chip)
                if isCurrent {
                    NowPlayingBarsView(isPlaying: isPlaying)
                }
            }
            .frame(
                width: LayoutMetrics.songRowArtworkSide,
                height: LayoutMetrics.songRowArtworkSide
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text("\(song.displayArtist) · \(song.displayAlbum)")
                    .font(Ty.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: Sp.s)

            if song.isFavorite {
                Image(systemName: "heart.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.pink)
                    .accessibilityLabel("已喜爱")
            }
            Text(song.durationText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Animated "now playing" indicator.
///
/// Each instance used to run its own `TimelineView` at 30fps, so a grid full of
/// playing cells drove several independent animation timelines and re-evaluated
/// a view body per frame per cell. The bars now animate with a repeating
/// SwiftUI animation on cheap, GPU-composited transforms: no per-frame view
/// re-evaluation and no timeline scheduler per cell.
struct NowPlayingBarsView: View {
    let isPlaying: Bool

    /// One phase per bar. A single shared value would scale all four together,
    /// which reads as a pulse rather than as a spectrum.
    @State private var phases: [Bool] = Array(repeating: false, count: 4)

    private let barCount = 4
    private let heights: [CGFloat] = [8, 12, 7, 10]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<barCount, id: \.self) { index in
                Capsule()
                    .fill(.white)
                    .frame(width: 2, height: heights[index])
                    .scaleEffect(y: barScale(index: index), anchor: .center)
            }
        }
        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
        .allowsHitTesting(false)
        .onAppear {
            guard isPlaying else { return }
            startSwing()
        }
        .onChange(of: isPlaying) { _, playing in
            // A repeating animation attached through `.animation(value:)` keeps
            // running once it has taken over the transform, even after the value
            // stops changing. Driving it imperatively instead lets the swing be
            // started and stopped on demand, so a paused row really is still.
            playing ? startSwing() : stopSwing()
        }
    }

    private func startSwing() {
        for index in 0..<barCount {
            withAnimation(
                .easeInOut(duration: 0.46 + Double(index) * 0.12)
                    .repeatForever(autoreverses: true)
                    .delay(Double(index) * 0.09)
            ) {
                phases[index] = true
            }
        }
    }

    private func stopSwing() {
        for index in 0..<barCount {
            withAnimation(.easeOut(duration: 0.2)) {
                phases[index] = false
            }
        }
    }

    /// Height of one bar. While playing the bars swing between two levels; while
    /// paused they hold a single static shape, so a paused row reads as paused
    /// instead of freezing mid-swing.
    private func barScale(index: Int) -> CGFloat {
        guard isPlaying else { return 0.55 }
        return phases[index] ? 1 : 0.42
    }
}
