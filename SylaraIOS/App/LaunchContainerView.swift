import SwiftUI
import UIKit

struct LaunchContainerView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    @State private var progress = 0.0
    @State private var isReady = false
    @State private var launchStarted = false
    @State private var artwork: UIImage?
    @State private var artworkTint: UIColor?

    var body: some View {
        ZStack {
            if isReady {
                RootView()
                    .transition(.opacity)
            } else {
                launchView
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.32), value: isReady)
        .task {
            guard !launchStarted else { return }
            launchStarted = true

            let duration = min(4, max(0.5, settings.launchAnimationDuration))
            withAnimation(.linear(duration: duration)) {
                progress = 1
            }

            let nanoseconds = UInt64(duration * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            isReady = true
        }
        .task(id: player.currentSong?.id) {
            await loadArtwork()
        }
    }

    private var launchView: some View {
        ZStack {
            launchBackground
                .ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer(minLength: 0)

                if let artwork {
                    // Drawn whole, never cropped or zoomed: the gradient behind
                    // blends the cover into the top and bottom edges.
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 290, maxHeight: 290)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(.white.opacity(0.16), lineWidth: 0.6)
                        }
                        .shadow(color: .black.opacity(0.34), radius: 34, y: 20)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                branding

                Spacer(minLength: 0)
            }
            .padding(36)
        }
        .animation(.easeInOut(duration: 0.45), value: artwork == nil)
    }

    private var launchBackground: some View {
        let base = artworkTint.map(Color.init(uiColor:)) ?? settings.tintColor
        return ZStack {
            LinearGradient(
                colors: [
                    base.opacity(0.98),
                    base.opacity(0.70),
                    Color.black.opacity(0.92)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [base.opacity(0.60), .clear],
                center: .top,
                startRadius: 8,
                endRadius: 460
            )

            Circle()
                .fill(.white.opacity(0.10))
                .frame(width: 360, height: 360)
                .blur(radius: 14)
                .offset(x: 130, y: -280)
        }
    }

    private var branding: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Text("Sylara")
                    .font(.system(size: 32, weight: .bold, design: .serif))
                    .italic()
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)

            Text("让声音回到它本来的样子")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))

            if settings.showLaunchProgress {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.white.opacity(0.18))
                        Capsule()
                            .fill(.white)
                            .frame(width: geometry.size.width * progress)
                    }
                }
                .frame(width: 190, height: 4)
                .padding(.top, 10)
            }
        }
    }

    private func loadArtwork() async {
        guard let song = player.currentSong else {
            artwork = nil
            artworkTint = nil
            return
        }
        let image = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 640)
        guard !Task.isCancelled else { return }
        artwork = image
        let tint = await ArtworkImageCache.shared.colorAsync(for: song)
        guard !Task.isCancelled else { return }
        artworkTint = tint
    }
}
