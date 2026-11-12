import SwiftUI
import UIKit

/// Reads and writes the single user-chosen background image.
///
/// One file at a time: choosing a new picture replaces the old one, so the
/// folder cannot grow without the user noticing.
enum BackgroundImageStore {
    static var directory: URL { AppDirectories.backgroundsDirectory }

    static func url(for name: String?) -> URL? {
        guard let name, !name.isEmpty else { return nil }
        return directory.appendingPathComponent(name)
    }

    static func load(name: String?) async -> UIImage? {
        guard let url = url(for: name), FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        // Reading off the main thread; `Data` is Sendable, `UIImage` is not, so
        // the decode stays here rather than inside the detached task.
        let data = await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url)
        }.value
        guard let data else { return nil }
        return UIImage(data: data)
    }

    /// Stores an image and returns its new file name.
    static func save(_ image: UIImage) throws -> String {
        try AppDirectories.prepare()
        let data = try compressed(image)
        let name = "background-\(UUID().uuidString).jpg"
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
        return name
    }

    static func delete(name: String?) {
        guard let url = url(for: name) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Longest edge 2048, quality 0.85.
    ///
    /// A phone photo is 4000px wide and several megabytes, and this one is shown
    /// blurred and dimmed behind text — the full resolution would only cost
    /// memory and startup time.
    private static func compressed(_ image: UIImage) throws -> Data {
        let maxSide: CGFloat = 2048
        let longest = max(image.size.width, image.size.height)
        let scale = longest > maxSide ? maxSide / longest : 1
        let size = CGSize(
            width: max(1, image.size.width * scale),
            height: max(1, image.size.height * scale)
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let data = resized.jpegData(compressionQuality: 0.85) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }
}

/// The layer behind every page.
///
/// Sits at the bottom of the root stack and never takes a touch. Content pages
/// are transparent by default, so they show it directly; `Form` screens need
/// `.pageSurface()` to give up their own grouped background.
struct PageBackgroundLayer: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    @State private var customImage: UIImage?
    @State private var artworkImage: UIImage?
    @State private var loadedArtworkSongID: UUID?

    private var displayed: UIImage? {
        switch settings.pageBackgroundStyle {
        case .system:
            return nil
        case .image:
            return customImage
        case .artwork:
            return artworkImage
        }
    }

    var body: some View {
        // The image lives in an `overlay` on a flexible `Color`, never as a
        // sibling in a stack: `scaledToFill()` reports the picture's pixel size
        // as its ideal size, and a parent stack sizes itself to its largest
        // child — which stretched the whole interface to the size of the photo
        // and threw every grid's column maths off.
        Color(uiColor: .systemBackground)
            .overlay {
                if let displayed {
                    Image(uiImage: displayed)
                        .resizable()
                        .scaledToFill()
                        // Pushed slightly past the frame before blurring: a
                        // blurred edge samples transparent pixels just outside
                        // the image and leaves a pale rim around the screen.
                        .scaleEffect(1.12)
                        .blur(radius: settings.pageBackgroundBlur)
                        .overlay(Color.black.opacity(settings.pageBackgroundDim))
                        .transition(.opacity)
                }
            }
            .clipped()
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(Motion.panel, value: settings.pageBackgroundStyle)
            .animation(Motion.panel, value: settings.pageBackgroundImageName)
            .task(id: settings.pageBackgroundImageName) {
                customImage = await BackgroundImageStore.load(name: settings.pageBackgroundImageName)
            }
            .task(id: player.currentSong?.id) {
                await loadArtwork()
            }
    }

    private func loadArtwork() async {
        guard let song = player.currentSong else {
            artworkImage = nil
            loadedArtworkSongID = nil
            return
        }
        guard loadedArtworkSongID != song.id else { return }
        // Same cache the player and the lock screen use, so switching to this
        // style does not decode anything twice.
        artworkImage = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 600)
        loadedArtworkSongID = song.id
    }
}

/// Lets a `Form`/`List` screen show the shared background.
private struct PageSurfaceModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(
                settings.pageBackgroundStyle == .system
                    ? AnyShapeStyle(Color(uiColor: .systemGroupedBackground))
                    : AnyShapeStyle(.ultraThinMaterial)
            )
    }
}

extension View {
    /// Gives a form screen the shared background instead of its own opaque
    /// grouped surface, while keeping the rows readable.
    func pageSurface() -> some View {
        modifier(PageSurfaceModifier())
    }

    /// For non-form screens that paint a grouped colour behind their content:
    /// keeps it when the app is on the system background, drops it when a
    /// custom background should show through.
    func pageBackdrop() -> some View {
        modifier(PageBackdropModifier())
    }
}

private struct PageBackdropModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    func body(content: Content) -> some View {
        content.background(
            settings.pageBackgroundStyle == .system
                ? AnyShapeStyle(Color(uiColor: .systemGroupedBackground))
                : AnyShapeStyle(Color.clear)
        )
    }
}
