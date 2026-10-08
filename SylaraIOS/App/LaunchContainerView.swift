import SwiftUI
import UIKit

struct LaunchContainerView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player

    @State private var progress = 0.0
    @State private var isReady = false
    @State private var restoreStarted = false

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
            guard !restoreStarted else { return }
            restoreStarted = true
            library.prepare()

            let songs = (try? library.fetchSongs()) ?? []
            await player.restoreLastSession(
                from: songs,
                honorResumeSetting: settings.resumePlayback
            )

            let duration = min(4, max(0.5, settings.launchAnimationDuration))
            withAnimation(.linear(duration: duration)) {
                progress = 1
            }

            let nanoseconds = UInt64(duration * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            isReady = true
        }
    }

    private var launchView: some View {
        ZStack {
            if let song = player.currentSong,
               let image = ArtworkImageCache.shared.image(for: song) {
                Color(uiColor: ArtworkImageCache.shared.color(for: song) ?? .black)
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(1.18)
                    .blur(radius: 34, opaque: true)
                    .saturation(2.0)
                    .opacity(0.94)
                    .ignoresSafeArea()
                LinearGradient(
                    colors: [Color.black.opacity(0.12), Color.black.opacity(0.58)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            } else {
                LinearGradient(
                    colors: [
                        settings.tintColor.opacity(0.95),
                        settings.tintColor.opacity(0.42),
                        Color.black.opacity(0.92)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
            }

            Circle()
                .fill(.white.opacity(0.12))
                .frame(width: 360, height: 360)
                .blur(radius: 12)
                .offset(x: 130, y: -260)

            Circle()
                .fill(settings.tintColor.opacity(0.24))
                .frame(width: 300, height: 300)
                .blur(radius: 45)
                .offset(x: -150, y: 280)

            VStack(spacing: 22) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 78, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.22), radius: 22, y: 12)

                Text("Sylara")
                    .font(.system(size: 42, weight: .bold, design: .serif))
                    .italic()
                    .foregroundStyle(.white)

                Text("让声音回到它本来的样子")
                    .font(.system(size: 14, weight: .medium))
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
                    .padding(.top, 12)
                }
            }
            .padding(36)
        }
        .animation(.easeInOut(duration: 0.45), value: player.currentSong?.id)
    }
}
