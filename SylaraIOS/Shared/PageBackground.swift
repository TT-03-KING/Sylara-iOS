import SwiftUI
import UIKit

/// Reads and writes the single user-chosen background image.
///
/// One file at a time: choosing a new picture replaces the old one, so the
/// folder cannot grow without the user noticing.
@MainActor
enum BackgroundImageStore {
    static var directory: URL { AppDirectories.backgroundsDirectory }

    /// The decoded picture stays resident: every tab switch rebuilds its layer
    /// and would otherwise re-read and re-decode the file from disk.
    private static var cache: (name: String, image: UIImage)?

    static func url(for name: String?) -> URL? {
        guard let name, !name.isEmpty else { return nil }
        return directory.appendingPathComponent(name)
    }

    static func load(name: String?) async -> UIImage? {
        guard let name, !name.isEmpty else { return nil }
        if let cache, cache.name == name {
            return cache.image
        }
        guard let url = url(for: name), FileManager.default.fileExists(atPath: url.path) else {
            AppLog.log("Page background: no file for \(name)")
            return nil
        }
        // Reading off the main thread; `Data` is Sendable, `UIImage` is not, so
        // the decode stays here rather than inside the detached task.
        let data = await Task.detached(priority: .userInitiated) {
            try? Data(contentsOf: url)
        }.value
        guard let data, let image = UIImage(data: data) else {
            AppLog.log("Page background: could not decode \(name)")
            return nil
        }
        cache = (name, image)
        return image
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

/// The layer behind one page.
///
/// It has to live **inside** each `NavigationStack`, not behind the whole
/// `TabView`: a navigation stack paints its own opaque system background over
/// whatever is underneath, which is why a background attached outside the stack
/// never appeared.
///
/// The same rule applies one level down — a screen pushed onto the stack covers
/// the root page, so it needs a copy of this layer of its own. `pageSurface()`
/// and `pageBackdrop()` supply it for those screens.
///
/// The picture is only rendered while the owning view is on screen. Five tabs
/// each holding a full-screen blurred texture would be five GPU passes for one
/// visible screen.
struct PageBackgroundLayer: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioPlayerService.self) private var player

    @State private var customImage: UIImage?
    @State private var artworkImage: UIImage?
    @State private var loadedArtworkSongID: UUID?
    @State private var isVisible = false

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
        Color(uiColor: .systemBackground)
            .overlay {
                if isVisible, let displayed {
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
                } else if isVisible, settings.pageBackgroundStyle != .system {
                    // A visible stand-in while the picture is still loading, and
                    // a way to tell "the layer is covered" apart from "the layer
                    // is here but has no picture".
                    LinearGradient(
                        colors: [
                            Color.accentColor.opacity(0.30),
                            Color.accentColor.opacity(0.08)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .clipped()
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(Motion.panel, value: settings.pageBackgroundStyle)
            .animation(Motion.panel, value: settings.pageBackgroundImageName)
            .task(id: settings.pageBackgroundImageName) {
                customImage = await BackgroundImageStore.load(
                    name: settings.pageBackgroundImageName
                )
                AppLog.log(
                    "Page background: style=\(settings.pageBackgroundStyle.rawValue) "
                        + "name=\(settings.pageBackgroundImageName ?? "nil") "
                        + "imageLoaded=\(customImage != nil)"
                )
            }
            .task(id: player.currentSong?.id) {
                await loadArtwork()
            }
            // Only the screen actually in front of the user decodes and blurs
            // the picture; a covered tab keeps its base colour and nothing else.
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
    }

    private func loadArtwork() async {
        guard let song = player.currentSong else {
            artworkImage = nil
            loadedArtworkSongID = nil
            AppLog.log("Page background: no current song for artwork background")
            return
        }
        guard loadedArtworkSongID != song.id else { return }
        // Same cache the player and the lock screen use, so switching to this
        // style does not decode anything twice.
        artworkImage = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 600)
        loadedArtworkSongID = song.id
        AppLog.log(
            "Page background: artwork for \(song.title) loaded=\(artworkImage != nil)"
        )
    }
}

/// Lets a `Form`/`List` screen show the shared background.
///
/// `.scrollContentBackground` only clears the scroll view's own backdrop; every
/// row keeps an opaque grouped card on top of it, which is why the settings
/// pages stayed white after the layer was added. `pageRow()` handles the rows;
/// this handles the surface they sit on.
private struct PageSurfaceModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    @ViewBuilder
    func body(content: Content) -> some View {
        if settings.pageBackgroundStyle == .system {
            content
                .scrollContentBackground(.hidden)
                .background(Color(uiColor: .systemGroupedBackground))
        } else {
            content
                .scrollContentBackground(.hidden)
                // The layer is redrawn here rather than shared with the root
                // page: a screen pushed onto the navigation stack sits above the
                // root, so it has to paint its own copy.
                .background { PageBackgroundLayer() }
        }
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
    ///
    /// `grouped: false` is for screens that were plain white rather than the
    /// grouped grey — matching whichever the screen used keeps the default look
    /// unchanged when no background is chosen.
    func pageBackdrop(grouped: Bool = true) -> some View {
        modifier(PageBackdropModifier(grouped: grouped))
    }

    /// Turns the opaque grouped card behind a `Form` row into a translucent
    /// panel. Applied to a `Group` wrapping a section's rows, it reaches every
    /// row in that section — `Section` itself cannot carry the modifier.
    func pageRow() -> some View {
        modifier(PageRowModifier())
    }
}

private struct PageBackdropModifier: ViewModifier {
    var grouped: Bool
    @Environment(AppSettings.self) private var settings

    @ViewBuilder
    func body(content: Content) -> some View {
        content
            // Harmless on a plain `ScrollView`; needed where the content is a
            // `List` whose scroll backdrop would otherwise stay white.
            .scrollContentBackground(.hidden)
            .background {
                if settings.pageBackgroundStyle == .system {
                    Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground)
                } else {
                    PageBackgroundLayer()
                }
            }
    }
}

private struct PageRowModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    @ViewBuilder
    func body(content: Content) -> some View {
        if settings.pageBackgroundStyle == .system {
            content
        } else {
            content.listRowBackground(PageRowSurface())
        }
    }
}

/// The row card when a page background is on.
///
/// A `Rectangle` rather than a colour with alpha: the grouped list already
/// clips each section to its rounded corners, so the material inherits the shape
/// while still sampling the picture behind the screen.
private struct PageRowSurface: View {
    var body: some View {
        Rectangle().fill(.ultraThinMaterial)
    }
}
