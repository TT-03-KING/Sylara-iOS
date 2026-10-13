import AVKit
import SwiftUI
import UIKit

struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player
    private let onClose: (() -> Void)?

    @State private var isScrubbing = false
    @State private var scrubProgress = 0.0
    @State private var activePanel: NowPlayingPanel = .none
    @State private var backgroundImage: UIImage?
    @State private var backgroundTint: UIColor?

    init(onClose: (() -> Void)? = nil) {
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
        .onAppear {
            // Entering the player always closes the keyboard, even if the user
            // was searching right before.
            Self.endSearchEditing()
        }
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
        // Both headers share this top inset, so switching panels does not jump
        // the whole layout by more than 40pt.
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, 16 + CGFloat(settings.playerHeaderYOffset))
    }

    private var compactHeader: some View {
        HStack(spacing: 12) {
            compactArtwork
            compactSongDetails

            Spacer(minLength: 4)

            Button {
                withAnimation(Motion.panel) {
                    activePanel = .none
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .minimumHitTarget()
            .accessibilityLabel("收起当前面板")
        }
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, 16 + CGFloat(settings.playerHeaderYOffset))
        .padding(.bottom, Sp.s)
    }

    private var standardContent: some View {
        ScrollView {
            VStack(spacing: Sp.xxl + Sp.xs) {
                largeArtwork
                largeSongDetails
            }
            .padding(.horizontal, Sp.playerGutter)
            .padding(.top, Sp.xxxl)
            .padding(.bottom, Sp.xxl + Sp.xs)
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
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, Sp.l + 2)
        .padding(.bottom, Sp.xxl - Sp.xxs)
    }

    private var background: some View {
        GeometryReader { geometry in
            ZStack {
                if player.currentSong != nil {
                    let baseColor = backgroundTint
                        ?? UIColor(red: 0.08, green: 0.10, blue: 0.12, alpha: 1)
                    Color(uiColor: baseColor)

                    if let backgroundImage {
                        Image(uiImage: backgroundImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .opacity(0.96)
                            .clipped()
                            // One flat scrim over the artwork instead of a
                            // second full-screen colour layer plus the gradient,
                            // which stacked up to more than 75% dark at the
                            // bottom and flattened the text contrast.
                            .overlay(Color.black.opacity(0.18))
                    }

                    LinearGradient(
                        colors: [
                            Color.clear,
                            Color(uiColor: baseColor).opacity(0.15),
                            Color(uiColor: baseColor).opacity(0.62)
                        ],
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
        .task(id: player.currentSong?.id) {
            await loadBackground()
        }
    }

    private func loadBackground() async {
        guard let song = player.currentSong else {
            backgroundTint = nil
            backgroundImage = nil
            return
        }
        let tint = await ArtworkImageCache.shared.colorAsync(for: song)
        guard !Task.isCancelled else { return }
        backgroundTint = tint
        let image = await ArtworkImageCache.shared.blurredImageAsync(for: song)
        guard !Task.isCancelled else { return }
        backgroundImage = image
    }

    private var largeArtwork: some View {
        ArtworkView(
            song: player.currentSong,
            cornerRadius: Rd.artworkLarge,
            symbolScale: 0.20,
            maxSide: 900
        )
        .frame(maxWidth: 352)
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: Rd.artworkLarge, style: .continuous))
        .transition(.opacity)
        .onTapGesture {
            togglePanel(.lyrics)
        }
    }

    private var compactArtwork: some View {
        ArtworkView(
            song: player.currentSong,
            cornerRadius: Rd.chip,
            symbolScale: 0.22,
            maxSide: 220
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
                .scaleEffect(y: isScrubbing ? 1.6 : 1, anchor: .center)
                .animation(.easeOut(duration: 0.18), value: isScrubbing)
                // The gesture is attached to a full-height container rather than
                // the 9pt bar: dragging a 9pt target is fiddly, and the bar sits
                // directly under a vertical scroll view.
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
            .frame(height: Hit.minimum)

            HStack {
                Text(timeText(isScrubbing ? scrubProgress * player.duration : player.currentTime))
                Spacer()
                Text(remainingTimeText(
                    isScrubbing ? scrubProgress * player.duration : player.currentTime,
                    duration: player.duration
                ))
            }
            .font(Ty.numeric)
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
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 32, weight: .bold))
                    .frame(width: 76, height: 76)
                    .foregroundStyle(.black)
                    .background(.white, in: Circle())
                    .overlay {
                        Circle()
                            .stroke(.black.opacity(0.08), lineWidth: 0.8)
                    }
                    .shadow(color: .black.opacity(0.24), radius: 18, y: 10)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .animation(Motion.panel, value: player.isPlaying)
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
        withAnimation(Motion.panel) {
            activePanel = activePanel == panel ? .none : panel
        }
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
        // The real picker fills the whole slot so the tap area matches the other
        // two buttons, and it is drawn with a clear tint so only the matching
        // SF Symbol on top is visible. (An invisible view is not tappable, which
        // is why hiding the picker behind a fake icon never worked.)
        ZStack {
            RoutePickerRepresentable()
                .frame(width: size, height: size)

            Image(systemName: "airplayaudio")
                .font(.system(size: max(21, size * 0.30), weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("选择播放设备")
    }
}

private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private enum NowPlayingPanel: Equatable {
    case none
    case lyrics
    case queue
}
