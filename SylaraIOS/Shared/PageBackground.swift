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

    /// Cache hit for callers that must draw on the very first frame.
    ///
    /// `load` is async even on a hit, so a screen that is entered a second time
    /// drew the placeholder gradient for one frame and swapped to the photo
    /// after — the flash.
    static func cached(name: String?) -> UIImage? {
        guard let name, !name.isEmpty, let cache, cache.name == name else { return nil }
        return cache.image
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
    @Environment(\.colorScheme) private var colorScheme

    @State private var customImage: UIImage?
    @State private var artworkImage: UIImage?
    @State private var loadedArtworkSongID: UUID?
    @State private var artworkTint: UIColor?

    private var canvas: some View {
        // The flexible `Color` is the canvas; the picture sits in an `overlay`
        // on top of it. A `scaledToFill` image placed directly in a stack
        // reports its own pixel size as its ideal size, and the stack then grows
        // to that — which once blew the whole interface up to the size of the
        // photo.
        Color(uiColor: .systemBackground)
            .overlay {
                ZStack {
                    switch settings.pageBackgroundStyle {
                    case .system:
                        EmptyView()
                    case .image:
                        customImageLayer
                    case .artwork:
                        artworkLayer
                    }

                    // One scrim for both styles, and its direction depends on
                    // the mode: dark mode lightens the text on top, so the
                    // picture is pushed darker; light mode has dark text, which
                    // needs it lighter.
                    if settings.pageBackgroundStyle != .system {
                        Color(colorScheme == .dark ? .black : .white)
                            .opacity(
                                colorScheme == .dark
                                    ? settings.pageBackgroundDim
                                    : settings.pageBackgroundLift
                            )
                    }
                }
            }
            // Deliberately not clipped. `clipped()` crops to the layout bounds,
            // and `ignoresSafeArea()` only lets the view paint past them — the
            // combination once left bands of the system background above and
            // below the photo. The 1.12 overflow sits off-screen, and this is
            // the bottom layer of the stack.
    }

    var body: some View {
        // No `GeometryReader`, and no offset.
        //
        // An earlier version sized and positioned the canvas from
        // `proxy.frame(in: .global)`. That frame keeps changing while a screen is
        // pushed or popped, so the picture was drawn at a moving offset for the
        // length of the transition and snapped into place when it ended — the
        // flash seen entering and leaving every sub-page and playlist. A
        // flexible `Color` that ignores the safe area fills the same screen
        // rectangle from any page, with nothing to animate.
        canvas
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
            // 封面身份参与任务 key：同一首歌换了封面源（地址被同步更新）时
            // 也要重新加载背景图与取色，只按 song.id 会一直用旧图。
            .task(id: player.currentSong.map { "\($0.id.uuidString)-\($0.artworkCacheKey)" }) {
                await loadArtwork()
            }
    }

    /// A chosen photo: filled edge to edge and blurred, because there is no
    /// meaningful "whole picture" to preserve here — any ratio has to be cropped
    /// to cover the screen.
    @ViewBuilder
    private var customImageLayer: some View {
        if let shown = customImage ?? BackgroundImageStore.cached(
            name: settings.pageBackgroundImageName
        ) {
            Image(uiImage: shown)
                .resizable()
                .scaledToFill()
                // Pushed slightly past the frame before blurring: a blurred edge
                // samples transparent pixels just outside the image and leaves a
                // pale rim around the screen.
                .scaleEffect(1.12)
                .blur(radius: settings.pageBackgroundBlur)
        } else {
            placeholderGradient
        }
    }

    /// The current cover, shown whole.
    ///
    /// Artwork is usually square while the screen is not, so filling the frame
    /// would crop it and stretching it would distort it. It is fitted instead,
    /// and the bands above and below are filled with the cover's own colour —
    /// the same base-plus-artwork arrangement the player uses.
    @ViewBuilder
    private var artworkLayer: some View {
        if let song = player.currentSong, let shown = shownArtwork(for: song) {
            ZStack {
                Color(uiColor: shownTint(for: song) ?? UIColor.systemBackground)
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: settings.pageBackgroundBlur)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            placeholderGradient
        }
    }

    /// The cover as a cache hit, so the first frame already has it.
    private func shownArtwork(for song: Song) -> UIImage? {
        if loadedArtworkSongID == song.id, let artworkImage {
            return artworkImage
        }
        return ArtworkImageCache.shared.cachedImage(for: song, maxSide: 600)
    }

    private func shownTint(for song: Song) -> UIColor? {
        if loadedArtworkSongID == song.id, let artworkTint {
            return artworkTint
        }
        return ArtworkImageCache.shared.cachedColor(for: song)
    }

    /// Shown while a picture is still loading — and as a telltale: if this is
    /// what the screen shows, the layer is there but has no image yet.
    private var placeholderGradient: some View {
        LinearGradient(
            colors: [
                Color.accentColor.opacity(0.30),
                Color.accentColor.opacity(0.08)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func loadArtwork() async {
        guard let song = player.currentSong else {
            artworkImage = nil
            artworkTint = nil
            loadedArtworkSongID = nil
            AppLog.log("Page background: no current song for artwork background")
            return
        }
        guard loadedArtworkSongID != song.id else { return }
        // Same cache the player and the lock screen use, so switching to this
        // style does not decode or sample anything twice.
        artworkImage = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 600)
        artworkTint = await ArtworkImageCache.shared.colorAsync(for: song)
        loadedArtworkSongID = song.id
        AppLog.log(
            "Page background: artwork for \(song.title) loaded=\(artworkImage != nil) "
                + "tint=\(artworkTint != nil)"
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
                // Kept here as well as on each row: a section without any of the
                // row-level modifier (a plain `Text`, a `Picker`) still loses
                // its hairlines this way.
                .listRowSeparator(.hidden)
                .background(Color(uiColor: .systemGroupedBackground))
        } else {
            content
                .scrollContentBackground(.hidden)
                .listRowSeparator(.hidden)
                // The layer is redrawn here rather than shared with the root
                // page: a screen pushed onto the navigation stack sits above the
                // root, so it has to paint its own copy. The bar draws no system
                // material either — that material was what flashed when the
                // page changed, especially right after a light/dark switch.
                .toolbarBackground(.hidden, for: .navigationBar)
                .background { PageBackgroundLayer() }
        }
    }
}

/// While a wallpaper is on, the navigation bar paints no material of its own.
///
/// The system bar background was what flashed: switching tabs, or returning
/// from a pushed page, briefly rendered the default bar material behind the
/// search field and the toolbar buttons before it went transparent again. With
/// no material at all there is nothing to flash — the wallpaper shows straight
/// through the bar, which is what the custom background promised anyway.
private struct PageNavigationBarModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        // 两种背景风格统一隐藏导航栏自身的材质。之前只在壁纸分支隐藏；系统
        // 背景的页面上滑时，栏的毛玻璃和发丝分隔线就露出来，和页面背景接不上。
        // 隐藏后页面自己的背景层一直延伸到栏下面（栏保持固定），滚动内容从
        // 标题底下穿过，不再有那道线。
        content
            .toolbarBackground(.hidden, for: .navigationBar)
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

    /// Applies to the four content-tab roots: no system bar material while a
    /// wallpaper is on, so tab switches and back-navigation cannot flash it.
    func pageNavigationBar() -> some View {
        modifier(PageNavigationBarModifier())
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
        if settings.pageBackgroundStyle == .system {
            content
                .scrollContentBackground(.hidden)
                .background {
                    Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground)
                }
        } else {
            content
                .scrollContentBackground(.hidden)
                // No system bar material on pushed pages either: it was what
                // flashed when switching pages, most noticeably right after a
                // light/dark appearance change.
                .toolbarBackground(.hidden, for: .navigationBar)
                .background { PageBackgroundLayer() }
        }
    }
}

private struct PageRowModifier: ViewModifier {
    @Environment(AppSettings.self) private var settings

    @ViewBuilder
    func body(content: Content) -> some View {
        if settings.pageBackgroundStyle == .system {
            // The hairlines break a section into separate pieces; without them
            // the rows read as one panel, which is what the grouped card is.
            content.listRowSeparator(.hidden)
        } else {
            content
                .listRowSeparator(.hidden)
                .listRowBackground(PageRowSurface())
        }
    }
}

/// The translucent panel a row sits on when a page background is on.
///
/// A plain colour with alpha rather than `.ultraThinMaterial`, and that is the
/// whole point. Material is rendered **per row**: each row blurred the strip of
/// picture behind itself, so two neighbouring strips came out a shade apart and
/// the seams showed up as horizontal bands across the section — the "分割感"
/// that survived hiding the separators. A translucent colour mixes linearly
/// against the same backdrop, so rows sharing a value join into one panel.
struct PageRowSurface: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle().fill(
            colorScheme == .dark
                // Lighter than the light-mode value on purpose: white text over
                // a photo stays readable well below half opacity, and a heavier
                // panel just turns the page into a black slab.
                ? Color.black.opacity(0.46)
                : Color.white.opacity(0.70)
        )
    }
}
