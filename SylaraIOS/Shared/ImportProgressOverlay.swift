import SwiftUI

struct ImportProgressOverlay: View {
    let progress: ImportProgress

    var body: some View {
        VStack(spacing: 14) {
            if progress.total > 1 {
                ProgressView(value: progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.accentColor)
            }
            Text(progress.title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
            if progress.total > 1 {
                Text("\(progress.completed) / \(progress.total)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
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
