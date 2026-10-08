import AVKit
import SwiftUI
import UIKit

struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player

    @State private var isScrubbing = false
    @State private var scrubProgress = 0.0
    @State private var showsLyrics = false
    @State private var showsQueue = false

    var body: some View {
        ZStack {
            background

            VStack(spacing: 0) {
                header

                ScrollView {
                    VStack(spacing: 24) {
                        artwork
                        songDetails
                        progressPanel
                        playbackControls
                        actionRow
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                    .padding(.bottom, 44)
                }
                .scrollIndicators(.hidden)
            }
        }
        .sheet(isPresented: $showsLyrics) {
            LyricsPanel()
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showsQueue) {
            PlaybackQueueView()
                .presentationDetents([.large])
        }
    }

    private var header: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 17, weight: .bold))
                    .frame(width: 42, height: 42)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起播放界面")

            Spacer()

            VStack(spacing: 2) {
                Text("正在播放")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(player.queueTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }

            Spacer()

            Color.clear
                .frame(width: 42, height: 42)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
    }

    private var background: some View {
        GeometryReader { geometry in
            ZStack {
                if let song = player.currentSong {
                    if let color = ArtworkImageCache.shared.color(for: song) {
                        Color(uiColor: color)
                    } else {
                        LinearGradient(
                            colors: [Color.accentColor, Color.black],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }

                    if let image = ArtworkImageCache.shared.image(for: song) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .scaleEffect(1.14)
                            .blur(radius: 54, opaque: true)
                            .saturation(1.85)
                            .opacity(0.92)
                            .clipped()
                    }

                    LinearGradient(
                        colors: [
                            Color.black.opacity(0.10),
                            Color.black.opacity(0.30),
                            Color.black.opacity(0.68)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.72), Color.black],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
    }

    private var artwork: some View {
        VStack(spacing: 14) {
            ArtworkView(
                song: player.currentSong,
                cornerRadius: 26,
                symbolScale: 0.20
            )
            .frame(maxWidth: 352)
            .shadow(color: .black.opacity(0.38), radius: 36, y: 22)

            if let song = player.currentSong, song.source == .mediaLibrary {
                Label(
                    song.isUnavailable ? "系统媒体库 · 受版权保护" : "系统媒体库",
                    systemImage: "music.note.list"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var songDetails: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(player.currentSong?.title ?? "未在播放")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .lineLimit(2)
                Text(player.currentSong?.displayArtist ?? "Sylara")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                if let song = player.currentSong {
                    library.toggleFavorite(song)
                }
            } label: {
                Image(systemName: player.currentSong?.isFavorite == true ? "star.fill" : "star")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(player.currentSong?.isFavorite == true ? Color.yellow : Color.primary)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.currentSong?.isFavorite == true ? "取消星标" : "添加星标")
        }
    }

    private var progressPanel: some View {
        VStack(spacing: 7) {
            GeometryReader { geometry in
                let progress = isScrubbing ? scrubProgress : player.progress
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.30))
                    Capsule()
                        .fill(Color.white.opacity(0.92))
                        .frame(width: geometry.size.width * progress)
                }
                .frame(height: 9)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isScrubbing = true
                            scrubProgress = min(1, max(0, value.location.x / geometry.size.width))
                        }
                        .onEnded { _ in
                            player.seek(to: scrubProgress * max(player.duration, 0))
                            isScrubbing = false
                        }
                )
            }
            .frame(height: 18)

            HStack {
                Text(timeText(isScrubbing ? scrubProgress * player.duration : player.currentTime))
                Spacer()
                Text(timeText(player.duration))
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 42) {
            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .frame(width: 54, height: 54)
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 32, weight: .bold))
                    .frame(width: 76, height: 76)
                    .background(.regularMaterial, in: Circle())
                    .overlay {
                        Circle()
                            .stroke(.white.opacity(0.22), lineWidth: 0.8)
                    }
            }

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .frame(width: 54, height: 54)
            }
        }
        .buttonStyle(.plain)
    }

    private var actionRow: some View {
        HStack(spacing: 12) {
            NowPlayingActionButton(
                title: "歌词",
                systemImage: "quote.bubble"
            ) {
                showsLyrics = true
            }

            RoutePickerButton()

            NowPlayingActionButton(
                title: "队列",
                systemImage: "list.bullet"
            ) {
                showsQueue = true
            }
        }
        .padding(.top, 2)
    }

    private func timeText(_ value: TimeInterval) -> String {
        let safeValue = value.isFinite ? max(0, value) : 0
        let total = Int(safeValue.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct LyricsPanel: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LyricsView()
                .background(.ultraThinMaterial)
                .navigationTitle("歌词")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

private struct NowPlayingActionButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.white.opacity(0.14), lineWidth: 0.6)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct RoutePickerButton: View {
    var body: some View {
        VStack(spacing: 7) {
            RoutePickerRepresentable()
                .frame(width: 24, height: 24)
            Text("输出")
                .font(.system(size: 11, weight: .medium))
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 0.6)
        }
    }
}

private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .label
        picker.accessibilityLabel = "选择播放设备"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
