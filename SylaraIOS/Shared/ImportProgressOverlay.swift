import SwiftUI
import UIKit

struct ImportProgressOverlay: View {
    let progress: ImportProgress

    @State private var artworkImage: UIImage?

    var body: some View {
        ZStack {
            // A visible scrim, so the block is explained. Previously the card
            // floated over a fully interactive list with no backdrop: taps in the
            // middle of the screen silently did nothing, which read as the app
            // being frozen rather than as a deliberate modal state.
            //
            // The scrim is deliberately hit-testable: importing moves files and
            // inserts rows, so letting taps through to start playback or delete a
            // song mid-import is what caused the app to fight itself. Making the
            // block visible is the fix; the block itself is intended.
            Color.black.opacity(0.12)
                .ignoresSafeArea()

            card
        }
        .transition(.opacity)
    }

    private var card: some View {
        VStack(spacing: Sp.l) {
            if let artworkImage {
                ImportingArtworkView(image: artworkImage)
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.primary)
                    .frame(width: Self.artworkSide, height: Self.artworkSide)
            }

            VStack(spacing: Sp.s + 1) {
                Text(progress.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                if progress.total > 1 {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(.primary)

                    Text("\(progress.completed) / \(progress.total)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(Sp.xl)
        .frame(maxWidth: 310)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.sheet, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Rd.sheet, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.22), radius: 30, y: 16)
        // Decoding the cover inside `body` re-decoded a full-size image on every
        // redraw, on the main thread, for a 96pt thumbnail.
        //
        // Keyed on the title and the artwork length together: the byte count
        // alone collides between two different covers of the same size, which
        // left the previous song's artwork on screen for the whole next import.
        .task(id: ArtworkDecodeKey(title: progress.title, byteCount: progress.artworkData?.count)) {
            await decodeArtwork()
        }
    }

    /// Identity for the artwork decode task.
    private struct ArtworkDecodeKey: Equatable {
        let title: String
        let byteCount: Int?
    }

    private static let artworkSide: CGFloat = 96

    private func decodeArtwork() async {
        guard let data = progress.artworkData else {
            artworkImage = nil
            return
        }
        let side = Self.artworkSide
        let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            autoreleasepool {
                guard let image = UIImage(data: data) else { return nil }
                let scale = min(1, (side * 2) / max(image.size.width, image.size.height))
                guard scale < 1 else { return image }
                let target = CGSize(
                    width: max(1, image.size.width * scale),
                    height: max(1, image.size.height * scale)
                )
                let format = UIGraphicsImageRendererFormat.default()
                format.scale = 1
                format.opaque = false
                return UIGraphicsImageRenderer(size: target, format: format).image { _ in
                    image.draw(in: CGRect(origin: .zero, size: target))
                }
            }
        }.value
        guard !Task.isCancelled else { return }
        artworkImage = decoded
    }
}

/// Cover of the song being imported. It simply fades and scales in, without any
/// animated highlight over the image itself.
private struct ImportingArtworkView: View {
    let image: UIImage

    @State private var appeared = false

    private let side: CGFloat = 96

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.6)
            }
            .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            .scaleEffect(appeared ? 1 : 0.9)
            .opacity(appeared ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: 0.22)) {
                    appeared = true
                }
            }
    }
}

struct MultiSelectionBar: View {
    let count: Int
    let onFavorite: () -> Void
    let onAddToPlaylist: () -> Void
    let onDelete: (() -> Void)?

    var body: some View {
        HStack(spacing: Sp.m) {
            Text("已选 \(count) 首")
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)

            // The glyphs stay small, but each control is padded out to the
            // minimum comfortable hit target.
            Button(action: onFavorite) {
                Image(systemName: "heart")
                    .frame(width: 34, height: 34)
            }
            .minimumHitTarget()
            .accessibilityLabel("收藏")

            Button(action: onAddToPlaylist) {
                Image(systemName: "text.badge.plus")
                    .frame(width: 34, height: 34)
            }
            .minimumHitTarget()
            .accessibilityLabel("加入歌单")

            if let onDelete {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .frame(width: 34, height: 34)
                }
                .minimumHitTarget()
                .accessibilityLabel("删除")
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, Sp.l)
        .padding(.vertical, Sp.s)
        .glassPanel(cornerRadius: Rd.panel)
        .padding(.horizontal, Sp.m)
        // 让开迷你播放条：它是浮在内容上的，不占安全区，条子不往上抬就会被它盖住。
        .padding(.bottom, LayoutMetrics.miniPlayerTotalHeight + Sp.s)
    }
}
