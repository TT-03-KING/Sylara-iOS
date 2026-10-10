import AVKit
import SwiftUI
import UIKit

struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player
    let namespace: Namespace.ID
    private let onClose: (() -> Void)?

    @State private var isScrubbing = false
    @State private var scrubProgress = 0.0
    @State private var activePanel: NowPlayingPanel = .none

    init(
        namespace: Namespace.ID,
        onClose: (() -> Void)? = nil
    ) {
        self.namespace = namespace
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            background

            VStack(spacing: 0) {
                if activePanel == .none {
                    standardHeader
                } else {
                    compactHeader
                }

                Group {
                    if activePanel == .none {
                        standardContent
                    } else {
                        expandedPanel
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomChrome
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }

    private var standardHeader: some View {
        HStack {
            Button {
                closePlayer()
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
                    .foregroundStyle(settings.playerTextColor.opacity(0.72))
                Text(player.queueTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(settings.playerTextColor)
                    .lineLimit(1)
            }

            Spacer()

            Color.clear
                .frame(width: 42, height: 42)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
    }

    private var compactHeader: some View {
        HStack(spacing: 12) {
            compactArtwork
            compactSongDetails

            Spacer(minLength: 4)

            Button {
                withAnimation(playerAnimation) {
                    activePanel = .none
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起当前面板")
        }
        .padding(.horizontal, 18)
        .padding(.top, 16 + CGFloat(settings.playerHeaderYOffset))
        .padding(.bottom, 8)
    }

    private var standardContent: some View {
        ScrollView {
            VStack(spacing: 30) {
                largeArtwork
                largeSongDetails
            }
            .padding(.horizontal, 22)
            .padding(.top, 34)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.hidden)
    }

    private var expandedPanel: some View {
        Group {
            switch activePanel {
            case .lyrics:
                LyricsView()
            case .queue:
                PlaybackQueueContent(showsNowPlayingHeader: false)
            case .none:
                EmptyView()
            }
        }
        .transition(.opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomChrome: some View {
        VStack(spacing: CGFloat(settings.playerBottomSpacing)) {
            progressPanel
            playbackControls
            actionRow
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 22)
    }

    private var background: some View {
        GeometryReader { geometry in
            ZStack {
                if let song = player.currentSong {
                    let fallback = UIColor(red: 0.08, green: 0.10, blue: 0.12, alpha: 1)
                    let topColor = ArtworkImageCache.shared.topEdgeColor(for: song)
                        ?? ArtworkImageCache.shared.color(for: song)
                        ?? fallback
                    let bottomColor = ArtworkImageCache.shared.bottomEdgeColor(for: song)
                        ?? fallback
                    let topMaskColor = darkened(topColor, factor: 0.58)
                    let bottomMaskColor = darkened(bottomColor, factor: 0.42)

                    Color(uiColor: topColor).opacity(0.34)
                    if let image = ArtworkImageCache.shared.blurredImage(for: song) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .opacity(0.92)
                            .overlay(Color(uiColor: bottomMaskColor).opacity(0.30))
                            .clipped()
                    }

                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: Color(uiColor: topMaskColor).opacity(0.82), location: 0),
                            .init(color: Color(uiColor: topMaskColor).opacity(0.48), location: 0.14),
                            .init(color: Color(uiColor: topMaskColor).opacity(0), location: 0.38)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .clear, location: 0.50),
                            .init(color: Color(uiColor: bottomMaskColor).opacity(0.36), location: 0.70),
                            .init(color: Color(uiColor: bottomMaskColor).opacity(0.68), location: 0.88),
                            .init(color: Color(uiColor: bottomMaskColor).opacity(0.88), location: 1)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Color.black
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .ignoresSafeArea()
    }

    private var largeArtwork: some View {
        ArtworkView(
            song: player.currentSong,
            cornerRadius: 26,
            symbolScale: 0.20
        )
        .frame(maxWidth: 352)
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.42), radius: 28, y: 18)
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
        }
        .matchedGeometryEffect(
            id: "nowPlayingArtwork",
            in: namespace,
            properties: .frame,
            anchor: .center
        )
        .transition(.opacity)
        .onTapGesture {
            togglePanel(.lyrics)
        }
    }

    private var compactArtwork: some View {
        ArtworkView(
            song: player.currentSong,
            cornerRadius: 10,
            symbolScale: 0.22
        )
        .frame(width: 54, height: 54)
        .transition(.opacity)
    }

    private var largeSongDetails: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(player.currentSong?.title ?? "未在播放")
                    .font(.system(
                        size: 24,
                        weight: settings.fontWeight(settings.playerTextWeight),
                        design: .rounded
                    ))
                    .foregroundStyle(settings.playerTextColor)
                    .lineLimit(2)
                Text(player.currentSong?.displayArtist ?? "Sylara")
                    .font(.system(
                        size: 15,
                        weight: settings.fontWeight(max(300, settings.playerTextWeight - 200))
                    ))
                    .foregroundStyle(settings.playerTextColor.opacity(0.74))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                player.toggleCurrentFavorite()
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

    private var compactSongDetails: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(player.currentSong?.title ?? "未在播放")
                .font(.system(
                    size: 15,
                    weight: settings.fontWeight(settings.playerTextWeight)
                ))
                .foregroundStyle(settings.playerTextColor)
                .lineLimit(1)
            Text(player.currentSong?.displayArtist ?? "Sylara")
                .font(.system(
                    size: 12,
                    weight: settings.fontWeight(max(300, settings.playerTextWeight - 200))
                ))
                .foregroundStyle(settings.playerTextColor.opacity(0.74))
                .lineLimit(1)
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
                            player.previewSeek(to: scrubProgress * max(player.duration, 0))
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
                Text(remainingTimeText(
                    isScrubbing ? scrubProgress * player.duration : player.currentTime,
                    duration: player.duration
                ))
            }
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(settings.playerTextColor.opacity(0.72))
        }
    }

    private var playbackControls: some View {
        HStack(spacing: max(34, CGFloat(settings.playerControlSize) - 14)) {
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
                ZStack {
                    Image(systemName: "play.fill")
                        .opacity(player.isPlaying ? 0 : 1)
                        .scaleEffect(player.isPlaying ? 0.72 : 1)
                    Image(systemName: "pause.fill")
                        .opacity(player.isPlaying ? 1 : 0)
                        .scaleEffect(player.isPlaying ? 1 : 0.72)
                }
                .font(.system(size: 32, weight: .bold))
                .frame(width: 76, height: 76)
                .foregroundStyle(.black)
                .background(.white, in: Circle())
                .overlay {
                    Circle()
                        .stroke(.black.opacity(0.08), lineWidth: 0.8)
                }
                .animation(.easeInOut(duration: 0.18), value: player.isPlaying)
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
        HStack(spacing: CGFloat(settings.playerActionSpacing)) {
            NowPlayingActionButton(
                systemImage: "quote.bubble",
                accessibilityLabel: "歌词",
                isActive: activePanel == .lyrics,
                size: CGFloat(settings.playerControlSize)
            ) {
                togglePanel(.lyrics)
            }

            RoutePickerButton(size: CGFloat(settings.playerControlSize))

            NowPlayingActionButton(
                systemImage: "list.bullet",
                accessibilityLabel: "播放队列",
                isActive: activePanel == .queue,
                size: CGFloat(settings.playerControlSize)
            ) {
                togglePanel(.queue)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func togglePanel(_ panel: NowPlayingPanel) {
        withAnimation(playerAnimation) {
            activePanel = activePanel == panel ? .none : panel
        }
    }

    private var playerAnimation: Animation {
        .easeInOut(duration: 0.28)
    }

    private func closePlayer() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func timeText(_ value: TimeInterval) -> String {
        let safeValue = value.isFinite ? max(0, value) : 0
        let total = Int(safeValue.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func remainingTimeText(_ current: TimeInterval, duration: TimeInterval) -> String {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeCurrent = current.isFinite ? min(max(0, current), safeDuration) : 0
        let total = Int(max(0, safeDuration - safeCurrent).rounded())
        return String(format: "-%d:%02d", total / 60, total % 60)
    }

    private func darkened(_ color: UIColor, factor: CGFloat) -> UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .black
        }
        return UIColor(
            red: red * factor,
            green: green * factor,
            blue: blue * factor,
            alpha: 1
        )
    }
}

private struct NowPlayingActionButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let isActive: Bool
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        let backgroundStyle = isActive
            ? AnyShapeStyle(Color.white.opacity(0.16))
            : AnyShapeStyle(Color.clear)
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: max(21, size * 0.30), weight: .semibold))
                .frame(width: size, height: size)
                .foregroundStyle(Color.white)
                .background(backgroundStyle, in: Circle())
            .overlay {
                Circle()
                    .stroke(isActive ? Color.white.opacity(0.18) : Color.clear, lineWidth: 0.7)
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct RoutePickerButton: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Image(systemName: "airplayaudio")
                .font(.system(size: max(21, size * 0.30), weight: .semibold))
                .foregroundStyle(.white)
            RoutePickerRepresentable()
                .opacity(0.001)
        }
            .frame(width: size, height: size)
            .background(Color.clear, in: Circle())
        .overlay {
            Circle()
                .stroke(Color.clear, lineWidth: 0.6)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.accessibilityLabel = "选择播放设备"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private enum NowPlayingPanel: Equatable {
    case none
    case lyrics
    case queue
}
