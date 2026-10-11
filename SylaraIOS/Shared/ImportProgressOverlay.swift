import SwiftUI
import UIKit

struct ImportProgressOverlay: View {
    let progress: ImportProgress

    var body: some View {
        VStack(spacing: 16) {
            if let image = artworkImage {
                ScanningArtworkView(image: image)
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.primary)
                    .frame(width: 96, height: 96)
            }

            VStack(spacing: 9) {
                Text(progress.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)

                if progress.total > 1 {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                        .tint(.primary)

                    Text("\(progress.completed) / \(progress.total)")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: 310)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.22), radius: 30, y: 16)
    }

    private var artworkImage: UIImage? {
        guard let data = progress.artworkData else { return nil }
        return UIImage(data: data)
    }
}

/// Cover being scanned in: a bright band keeps sweeping over the artwork while
/// the library import walks through the songs.
private struct ScanningArtworkView: View {
    let image: UIImage

    @State private var sweep: CGFloat = -0.36
    @State private var appeared = false

    private let side: CGFloat = 96

    var body: some View {
        ZStack {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)

            LinearGradient(
                colors: [.clear, .white.opacity(0.72), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: side * 0.46)
            .offset(y: sweep * side)
            .blendMode(.plusLighter)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(.white.opacity(0.22), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .scaleEffect(appeared ? 1 : 0.9)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: 0.22)) {
                appeared = true
            }
            withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) {
                sweep = 0.74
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
        HStack(spacing: 12) {
            Text("已选 \(count) 首")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onFavorite) {
                Image(systemName: "heart")
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel("收藏")

            Button(action: onAddToPlaylist) {
                Image(systemName: "text.badge.plus")
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel("加入歌单")

            if let onDelete {
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("删除")
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassPanel(cornerRadius: 18)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}
