import SwiftUI

struct NowPlayingView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player

    @State private var isScrubbing = false
    @State private var scrubProgress = 0.0
    @State private var showsQueue = false

    var body: some View {
        ZStack {
            background

            ScrollView {
                VStack(spacing: 20) {
                    Capsule()
                        .fill(.secondary.opacity(0.45))
                        .frame(width: 38, height: 5)
                        .padding(.top, 6)

                    artwork
                    songDetails
                    progressPanel
                    playbackControls
                    lyricSection
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 40)
            }
            .scrollIndicators(.hidden)
        }
        .presentationDragIndicator(.hidden)
        .presentationBackground(.ultraThinMaterial)
        .sheet(isPresented: $showsQueue) {
            PlaybackQueueView()
                .presentationDetents([.medium, .large])
        }
    }

    private var background: some View {
        ZStack {
            if let song = player.currentSong {
                ArtworkView(song: song, cornerRadius: 0)
                    .scaleEffect(1.5)
                    .blur(radius: 70)
                    .opacity(0.55)
                    .ignoresSafeArea()
            }
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()
        }
    }

    private var artwork: some View {
        VStack(spacing: 14) {
            ArtworkView(
                song: player.currentSong,
                cornerRadius: 24,
                symbolScale: 0.20
            )
            .frame(maxWidth: 340)
            .shadow(color: .black.opacity(0.28), radius: 34, y: 20)

            if let song = player.currentSong, song.source == .mediaLibrary {
                Label(
                    song.isUnavailable ? "系统媒体库 · 受版权保护" : "系统媒体库",
                    systemImage: "music.note.list"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private var songDetails: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(player.currentSong?.title ?? "未在播放")
                    .font(.system(size: 23, weight: .bold, design: .rounded))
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
                Image(systemName: player.currentSong?.isFavorite == true ? "heart.fill" : "heart")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(player.currentSong?.isFavorite == true ? .pink : .primary)
                    .frame(width: 42, height: 42)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.currentSong?.isFavorite == true ? "取消喜爱" : "加入喜爱")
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
                        .fill(Color.primary.opacity(0.82))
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
        HStack(spacing: 14) {
            Button {
                player.cyclePlaybackMode()
            } label: {
                Image(systemName: player.playbackMode.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 42, height: 42)
            }
            .overlay(alignment: .bottom) {
                if player.playbackMode != .sequential {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 4, height: 4)
                        .offset(y: 5)
                }
            }

            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .frame(width: 46, height: 46)
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 28, weight: .bold))
                    .frame(width: 68, height: 68)
                    .background(.thinMaterial, in: Circle())
                    .overlay {
                        Circle()
                            .stroke(.white.opacity(0.18), lineWidth: 0.7)
                    }
            }

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .frame(width: 46, height: 46)
            }

            Button {
                player.cycleRepeatMode()
            } label: {
                Image(systemName: player.repeatMode.icon)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 42, height: 42)
            }
            .overlay(alignment: .bottom) {
                if player.repeatMode != .off {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 4, height: 4)
                        .offset(y: 5)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var lyricSection: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lyrics")
                        .font(.system(size: 18, weight: .bold, design: .serif))
                        .italic()
                    Text(player.queueTitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    showsQueue = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放队列")
            }
            .frame(maxWidth: .infinity)

            LyricsView()
                .frame(minHeight: 360, maxHeight: 520)
                .glassPanel(cornerRadius: 24)
        }
    }

    private func timeText(_ value: TimeInterval) -> String {
        let safeValue = value.isFinite ? max(0, value) : 0
        let total = Int(safeValue.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
