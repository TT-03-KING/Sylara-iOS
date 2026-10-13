import SwiftUI
import UIKit

/// The playing song's cover, blown up and blurred, drawn as a page background
/// when the user picks the "跟随封面" appearance.
///
/// It is drawn *inside* a page rather than behind the `TabView`. A backdrop
/// sitting behind the tab view is at the mercy of whatever the system draws in
/// between — the tab view's own backing view, a navigation stack's background —
/// and when one of those is opaque the setting looks like it does nothing.
struct ArtworkBackdropView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    @State private var artwork: UIImage?
    @State private var tint: Color?

    var body: some View {
        ZStack {
            baseGradient

            GeometryReader { geometry in
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
            }

            // Keeps labels legible over an arbitrary cover without flattening the
            // whole screen into one dark slab.
            LinearGradient(
                colors: [
                    .black.opacity(0.30),
                    .black.opacity(0.52),
                    .black.opacity(0.36)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: loadKey) {
            await load()
        }
    }

    /// Sampled cover colour, so the backdrop already reads as "this song" while
    /// the blurred image is still being decoded. A song without cover art falls
    /// back to the app's tint instead of black, so the setting still visibly
    /// follows the song in that case.
    private var baseGradient: some View {
        let base = tint ?? (player.currentSong == nil ? Color.black : settings.tintColor)
        return LinearGradient(
            colors: [
                base.opacity(0.95),
                base.opacity(0.72),
                Color.black.opacity(0.86)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// The song whose cover drives the backdrop, or nil when the setting is off.
    private var loadKey: String? {
        guard settings.appearance == .followArtwork,
              let song = player.currentSong else {
            return nil
        }
        return "\(song.id.uuidString)-\(song.artworkCacheKey)"
    }

    private func load() async {
        guard settings.appearance == .followArtwork,
              let song = player.currentSong else {
            artwork = nil
            tint = nil
            return
        }
        let key = loadKey
        // Colour first: it is cheap and resolution independent, so the backdrop
        // has the right hue immediately instead of flashing black.
        let sampled = await ArtworkImageCache.shared.colorAsync(for: song)
        guard !Task.isCancelled, loadKey == key else { return }
        tint = sampled.map(Color.init(uiColor:))

        let blurred = await ArtworkImageCache.shared.blurredImageAsync(for: song, maxSide: 480)
        guard !Task.isCancelled, loadKey == key else { return }
        artwork = blurred
    }
}

extension View {
    /// Draws the playing song's blurred cover behind this page.
    ///
    /// `background` rather than a `ZStack` layer: a backdrop that ignores the safe
    /// area would otherwise report a full-screen size, and the page laid out next
    /// to it in the stack would grow with it.
    func artworkBackdrop() -> some View {
        background {
            ArtworkBackdropView()
        }
    }
}
