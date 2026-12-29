import SwiftUI
import UIKit
import CoreImage

/// Wrapper that lets a decoded image travel between actors explicitly.
private struct SendableImage: @unchecked Sendable {
    let image: UIImage
}

private struct ArtworkRequest: Sendable {
    var artworkData: Data?
    var mediaLibraryID: String?
    /// Where an online song's cover lives. Used when the row has no stored
    /// artwork, which is now the normal state for a streamed song.
    var onlineArtworkURL: URL?
    var maxSide: CGFloat
}

private let artworkBlurContext = CIContext(options: [.useSoftwareRenderer: false])

@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    private let images = NSCache<NSString, UIImage>()
    private let colors = NSCache<NSString, UIColor>()
    private let luminances = NSCache<NSString, NSNumber>()
    private let blurredImages = NSCache<NSString, UIImage>()
    private let imageContext = CIContext(options: [.useSoftwareRenderer: false])
    private var artworkVersions: [UUID: String] = [:]

    /// Cache lookup only, for callers that run synchronously on the main thread.
    ///
    /// It used to decode `artworkData` on every miss — a multi-megabyte JPEG
    /// inflated on the main thread each time the now playing payload was rebuilt —
    /// and, worse, to fall through to `MPMediaQuery` for media-library songs,
    /// which walks the whole system library. Both belong on the async path; a miss
    /// here returns nil and the caller fills the cover in later.
    func image(for song: Song) -> UIImage? {
        let key = cacheKey(for: song, prefix: "image")
        if let cached = images.object(forKey: key) {
            return cached
        }
        // 锁屏静态封面按 2048 解码并缓存，必须排在候选首位，否则同步查找
        // miss 会让锁屏退回灰色占位图、再异步重解一次。其余是列表等小尺寸。
        for candidate: CGFloat in [
            AnimatedArtworkAspect.lockScreenArtworkSide, 900, 600, 480, 420, 320, 220
        ] {
            if let image = images.object(forKey: imageKey(for: song, maxSide: candidate)) {
                return image
            }
        }
        return nil
    }

    /// 只取「全分辨率（锁屏级 2048）」那一档缓存；小尺寸的列表/背景图（600/900）
    /// 算未就绪。锁屏 3:4 预览与静态循环视频必须用 2048 封面生成——拿小图放大
    /// 会被 1412 画布放大 1.5 倍以上，糊，而且 animated artwork 会按歌曲缓存锁死。
    func lockScreenImage(for song: Song) -> UIImage? {
        images.object(forKey: imageKey(for: song, maxSide: AnimatedArtworkAspect.lockScreenArtworkSide))
    }

    /// Decodes, downscales and caches cover art away from the main thread.
    func imageAsync(for song: Song, maxSide: CGFloat) async -> UIImage? {
        let key = imageKey(for: song, maxSide: maxSide)
        if let cached = images.object(forKey: key) {
            return cached
        }
        let request = ArtworkRequest(
            artworkData: song.artworkData,
            mediaLibraryID: song.mediaLibraryID,
            onlineArtworkURL: song.onlineArtworkURL.flatMap(URL.init(string:)),
            maxSide: maxSide
        )
        guard let image = await Self.renderImage(request) else { return nil }
        images.setObject(image, forKey: key)
        return image
    }

    /// Cache hit without any decoding work, for views that render immediately.
    ///
    /// Falls back to a larger cached rendition of the same cover. Sizes are cached
    /// separately — the player's large artwork is 900pt and its compact header is
    /// 220pt — so without this, switching panels missed the 220 cache, drew the
    /// placeholder for a frame, and only then decoded. Any larger entry is
    /// visually identical once SwiftUI scales it down, and using it is what makes
    /// the transition seamless.
    func cachedImage(for song: Song, maxSide: CGFloat) -> UIImage? {
        let key = imageKey(for: song, maxSide: maxSide)
        if let exact = images.object(forKey: key) {
            return exact
        }
        return largerCachedImage(for: song, atLeast: maxSide)
    }

    /// The smallest cached rendition that is at least `maxSide` wide.
    ///
    /// Segmented rather than exhaustive: the app only ever asks for a handful of
    /// sizes, and walking them in ascending order finds the closest one that is
    /// big enough before the much larger player artwork.
    private func largerCachedImage(for song: Song, atLeast maxSide: CGFloat) -> UIImage? {
        // Every size the app actually requests, ascending. Smaller sizes are
        // filtered out: scaling one up would look worse than the placeholder.
        let candidateSides: [CGFloat] = [220, 320, 420, 480, 600, 900, AnimatedArtworkAspect.lockScreenArtworkSide]
        for side in candidateSides where side > maxSide {
            if let image = images.object(forKey: imageKey(for: song, maxSide: side)) {
                return image
            }
        }
        return nil
    }

    private func imageKey(for song: Song, maxSide: CGFloat) -> NSString {
        artworkKey(songID: song.id, key: song.artworkCacheKey, maxSide: maxSide)
    }

    /// Puts an already decoded cover into the cache under the same key
    /// `imageAsync` would have produced, so later synchronous lookups hit.
    func store(_ image: UIImage, for song: Song, maxSide: CGFloat) {
        images.setObject(image, forKey: imageKey(for: song, maxSide: maxSide))
    }

    /// Same, from values instead of the model.
    ///
    /// Needed by the paths that decode after an `await`, where reading the
    /// `@Model` again would be a fault on a possibly invalidated object.
    func store(_ image: UIImage, songID: UUID, artworkKey key: String, maxSide: CGFloat) {
        images.setObject(image, forKey: artworkKey(songID: songID, key: key, maxSide: maxSide))
    }

    private func artworkKey(songID: UUID, key: String, maxSide: CGFloat) -> NSString {
        "image-\(songID.uuidString)-\(key)-\(Int(maxSide))" as NSString
    }

    /// Decodes a cover from plain values, for callers that cannot keep a `Song`
    /// alive across an `await`.
    ///
    /// A SwiftData model read after an `await` may already have been invalidated
    /// by a save or a background merge; touching it then is a fault on a dead
    /// object. This path takes the artwork payload and the media id as values, so
    /// the model is only read on the main actor before the work starts.
    func decodedArtwork(
        artworkData: Data?,
        mediaLibraryID: String?,
        onlineArtworkURL: URL? = nil,
        maxSide: CGFloat
    ) async -> UIImage? {
        let request = ArtworkRequest(
            artworkData: artworkData,
            mediaLibraryID: mediaLibraryID,
            onlineArtworkURL: onlineArtworkURL,
            maxSide: maxSide
        )
        return await Self.renderImage(request)
    }

    /// Cache hit for the accent colour, without sampling anything.
    ///
    /// The background layer needs it on its very first frame; going through the
    /// async path meant one frame of grey behind the cover, which reads as a
    /// flash when a screen is entered the second time and everything else is
    /// already drawn.
    func cachedColor(for song: Song) -> UIColor? {
        colors.object(forKey: "color-\(song.id.uuidString)-\(song.artworkCacheKey)" as NSString)
    }

    func colorAsync(for song: Song) async -> UIColor? {
        let key = "color-\(song.id.uuidString)-\(song.artworkCacheKey)" as NSString
        if let cached = colors.object(forKey: key) {
            return cached
        }
        guard let image = await imageAsync(for: song, maxSide: 320),
              let color = Self.vividColor(from: image) else {
            return nil
        }
        colors.setObject(color, forKey: key)
        return color
    }

    func blurredImageAsync(for song: Song, maxSide: CGFloat = 480) async -> UIImage? {
        let key = "blur-\(song.id.uuidString)-\(song.artworkCacheKey)-\(Int(maxSide))" as NSString
        if let cached = blurredImages.object(forKey: key) {
            return cached
        }
        guard let image = await imageAsync(for: song, maxSide: maxSide) else { return nil }
        let boxed = SendableImage(image: image)
        let blurred = await Task.detached(priority: .userInitiated) { () -> SendableImage? in
            guard let input = CIImage(image: boxed.image) else { return nil }
            let extent = input.extent
            let output = input
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 26)
                .cropped(to: extent)
            guard let cgImage = artworkBlurContext.createCGImage(
                output,
                from: extent
            ) else {
                return nil
            }
            return SendableImage(image: UIImage(cgImage: cgImage))
        }.value
        guard let result = blurred?.image else { return nil }
        blurredImages.setObject(result, forKey: key)
        return result
    }

    private nonisolated static func renderImage(_ request: ArtworkRequest) async -> UIImage? {
        let wantsHiRes = request.maxSide > 900
        let lockSide = AnimatedArtworkAspect.lockScreenArtworkSide

        // 入库的 artworkData（本地导入/媒体库预取/在线回填）统一压到 900。
        // 先解出它作为兜底：锁屏要 2048 而源图不够时再按来源升级，升级失败
        // 就退回这张图——总比锁屏停在占位图强。
        var fallback: UIImage?
        if let data = request.artworkData {
            fallback = autoreleasepool { () -> UIImage? in
                guard let image = UIImage(data: data) else { return nil }
                return downscaled(image, maxSide: request.maxSide)
            }
            if let image = fallback {
                let sourceSide = max(image.size.width, image.size.height)
                if !wantsHiRes || sourceSide >= request.maxSide {
                    return image
                }
            }
        }

        // 在线歌：封面正文在磁盘缓存里，`dataOrFetch` 先查文件，切歌时无需
        // 再等 CDN。只有锁屏静态封面（maxSide = 2048）才把网易云 ?param= 升到
        // 2048——全屏请求 1284×1712 的 3:4 资源，1:1 封面至少要 1712 高才不糊。
        // 播放页大图（900）与列表小图走原 URL，避免下载/缓存翻倍。
        if let url = request.onlineArtworkURL {
            let fetchURL = request.maxSide >= lockSide
                ? Self.upgradedNeteaseCover(url, side: Int(lockSide))
                : url
            if let data = await CoverDiskCache.dataOrFetch(for: fetchURL) {
                let upgraded = autoreleasepool { () -> UIImage? in
                    guard let image = UIImage(data: data) else { return nil }
                    return downscaled(image, maxSide: request.maxSide)
                }
                if let upgraded { return upgraded }
            }
        }

        // 媒体库歌：实时向系统取大图（跟随 maxSide），绕开入库的 900 压缩图。
        // 媒体项查询是 main-actor API 且冷缓存会遍历整个资料库，包起来以免
        // 同步路径在主线程付这个代价。
        if let mediaLibraryID = request.mediaLibraryID {
            let boxed = await MainActor.run { () -> SendableImage? in
                guard let item = MediaLibraryService.mediaItem(withPersistentID: mediaLibraryID),
                      let image = item.artwork?.image(
                        at: CGSize(width: request.maxSide, height: request.maxSide)
                      ) else {
                    return nil
                }
                return SendableImage(image: image)
            }
            if let image = boxed?.image {
                return downscaled(image, maxSide: request.maxSide)
            }
        }

        return fallback
    }

    /// 把网易云封面 URL 的 `?param=` 升级到指定边长（无 param 则追加）。
    /// 非网易云域名原样返回——该 CDN 参数是网易云专属能力。
    private nonisolated static func upgradedNeteaseCover(_ url: URL, side: Int) -> URL {
        guard url.host?.hasSuffix("music.126.net") == true else { return url }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let items = comps.queryItems ?? []
        let replacement = URLQueryItem(name: "param", value: "\(side)y\(side)")
        if items.contains(where: { $0.name == "param" }) {
            comps.queryItems = items.map { $0.name == "param" ? replacement : $0 }
        } else {
            comps.queryItems = items + [replacement]
        }
        return comps.url ?? url
    }

    private nonisolated static func downscaled(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let side = max(image.size.width, image.size.height)
        guard side > maxSide, side > 1, maxSide > 1 else { return image }
        let scale = maxSide / side
        let target = CGSize(
            width: max(1, (image.size.width * scale).rounded()),
            height: max(1, (image.size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    private static func vividColor(from image: UIImage) -> UIColor? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format)
        let averageImage = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        guard let cgImage = averageImage.cgImage else { return nil }

        let width = cgImage.width
        let height = cgImage.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let red = CGFloat(pixels[0]) / 255
        let green = CGFloat(pixels[1]) / 255
        let blue = CGFloat(pixels[2]) / 255
        let average = UIColor(red: red, green: green, blue: blue, alpha: 1)

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        average.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        return UIColor(
            hue: hue,
            saturation: min(1, max(0.42, saturation * 1.7)),
            brightness: min(0.72, max(0.34, brightness * 0.92)),
            alpha: 1
        )
    }

    func color(for song: Song) -> UIColor? {
        let key = cacheKey(for: song, prefix: "color")
        if let cached = colors.object(forKey: key) {
            return cached
        }
        guard let image = image(for: song) else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format)
        let averageImage = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        guard let cgImage = averageImage.cgImage else { return nil }

        let width = cgImage.width
        let height = cgImage.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let red = CGFloat(pixels[0]) / 255
        let green = CGFloat(pixels[1]) / 255
        let blue = CGFloat(pixels[2]) / 255
        let average = UIColor(red: red, green: green, blue: blue, alpha: 1)

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        average.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        let vivid = UIColor(
            hue: hue,
            saturation: min(1, max(0.52, saturation * 1.7)),
            brightness: min(0.72, max(0.34, brightness * 0.92)),
            alpha: 1
        )
        colors.setObject(vivid, forKey: key)
        return vivid
    }

    /// 封面平均相对亮度（0=黑，1=白），供歌词墨色自适应对比度使用。
    /// 同步缓存命中，不触发解码；返回 nil 表示封面尚未缓存。
    func meanLuminance(for song: Song) -> CGFloat? {
        let key = cacheKey(for: song, prefix: "lum")
        if let cached = luminances.object(forKey: key) {
            return CGFloat(cached.doubleValue)
        }
        guard let image = image(for: song) else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format)
        let average = renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        guard let cg = average.cgImage,
              let context = CGContext(
                  data: nil,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = context.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: 4)
        let r = CGFloat(pixels[0]) / 255
        let g = CGFloat(pixels[1]) / 255
        let b = CGFloat(pixels[2]) / 255
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        luminances.setObject(NSNumber(value: Double(lum)), forKey: key)
        return lum
    }

    func blurredImage(for song: Song) -> UIImage? {
        let key = cacheKey(for: song, prefix: "blur")
        if let cached = blurredImages.object(forKey: key) {
            return cached
        }
        guard let image = image(for: song),
              let input = CIImage(image: image) else {
            return nil
        }
        let extent = input.extent
        let output = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 30)
            .cropped(to: extent)
        guard let cgImage = imageContext.createCGImage(output, from: extent) else {
            return nil
        }
        let blurred = UIImage(cgImage: cgImage)
        blurredImages.setObject(blurred, forKey: key)
        return blurred
    }

    func remove(songID: UUID) {
        Song.invalidateArtworkKey(for: songID)
        guard let version = artworkVersions.removeValue(forKey: songID) else { return }
        removeCacheEntries(for: songID, version: version)
    }

    /// Drops every decoded cover, colour and blur at once. Used when the library
    /// is erased so no artwork from the old songs stays resident in memory.
    func removeAll() {
        for songID in artworkVersions.keys {
            Song.invalidateArtworkKey(for: songID)
        }
        images.removeAllObjects()
        colors.removeAllObjects()
        blurredImages.removeAllObjects()
        artworkVersions.removeAll()
    }

    private func cacheKey(for song: Song, prefix: String) -> NSString {
        let version = song.artworkCacheKey
        if let previousVersion = artworkVersions[song.id],
           previousVersion != version {
            removeCacheEntries(for: song.id, version: previousVersion)
        }
        artworkVersions[song.id] = version
        return "\(prefix)-\(song.id.uuidString)-\(version)" as NSString
    }

    private func removeCacheEntries(for songID: UUID, version: String) {
        // 图片键带尺寸后缀（`image-<id>-<key>-<maxSide>`，见 imageKey），
        // 必须按各尺寸逐个删；旧的"无尺寸"键格式早已不存在，只删它等于
        // 什么都没清——底部播放条命中残留的 320/600 旧封面就是这么来的。
        for side in [220, 320, 420, 480, 600, 900, Int(AnimatedArtworkAspect.lockScreenArtworkSide)] {
            images.removeObject(
                forKey: "image-\(songID.uuidString)-\(version)-\(side)" as NSString
            )
        }
        images.removeObject(forKey: "image-\(songID.uuidString)-\(version)" as NSString)
        colors.removeObject(forKey: "color-\(songID.uuidString)-\(version)" as NSString)
        for side in [320, 480, 600] {
            blurredImages.removeObject(
                forKey: "blur-\(songID.uuidString)-\(version)-\(side)" as NSString
            )
        }
        blurredImages.removeObject(forKey: "blur-\(songID.uuidString)-\(version)" as NSString)
    }
}

struct ArtworkView: View {
    let song: Song?
    var cornerRadius: CGFloat = 14
    var symbolScale: CGFloat = 0.28
    var maxSide: CGFloat = 420

    @State private var artwork: UIImage?
    @State private var artworkKey: String?

    var body: some View {
        // The square is declared first, on an empty flexible area, so nothing
        // inside can influence the artwork's size. `Image` + `.scaledToFill()`
        // does not report a stable ideal size: it forwards the image's own aspect
        // ratio to its parent. Inside an adaptive `LazyVGrid` that let a
        // non-square cover (e.g. a 3:2 scan) request extra width, widening its own
        // column, and the corner-radius clip then followed that oversized frame —
        // which is why only such covers looked stretched and unclipped while
        // square covers in the same row stayed correct.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The cover is drawn as an overlay, and clipped inside this overlay,
            // so it is cut to the square that was already decided instead of
            // proposing a size of its own.
            .overlay {
                ZStack {
                    placeholder
                    if let displayed {
                        Image(uiImage: displayed)
                            .resizable()
                            .scaledToFill()
                    } else {
                        // Sized from the artwork box rather than a measured
                        // container: a `GeometryReader` per cell added a layout
                        // pass for every visible cover just to compute one glyph
                        // size.
                        //
                        // `.secondary` rather than white: the placeholder is a
                        // light grey fill, so a white glyph was nearly invisible
                        // on it in light mode.
                        Image(systemName: "music.note")
                            .font(.system(size: 30 * (symbolScale / 0.28), weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                // Clipping here bounds the fill overflow to the square. Without
                // it a cover could paint over the neighbouring cell even though
                // the corner radius below still looked correct.
                .clipped()
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: loadKey) {
                await loadArtwork()
            }
    }

    /// Never draws a cover that belongs to another song, and prefers the cached
    /// image of the current one so switching songs shows it immediately instead
    /// of flashing the previous cover for a frame.
    private var displayed: UIImage? {
        if let artwork, artworkKey == loadKey {
            return artwork
        }
        guard let song else { return nil }
        return ArtworkImageCache.shared.cachedImage(for: song, maxSide: maxSide)
    }

    private var loadKey: String {
        guard let song else { return "none" }
        return "\(song.id.uuidString)-\(song.artworkCacheKey)-\(Int(maxSide))"
    }

    private func loadArtwork() async {
        guard let song else {
            artwork = nil
            artworkKey = nil
            return
        }
        if artworkKey != loadKey {
            // Never show the previous song's cover while the new one loads.
            artwork = nil
        }
        if let cached = ArtworkImageCache.shared.cachedImage(for: song, maxSide: maxSide) {
            artwork = cached
            artworkKey = loadKey
            return
        }
        let image = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: maxSide)
        guard !Task.isCancelled else { return }
        artwork = image
        artworkKey = loadKey
    }

    /// Shown for the moment before a cover is ready.
    ///
    /// Deliberately neutral. This used to be a gradient whose hue came from
    /// hashing the song's title/artist/album, so most songs got a colour that had
    /// no relationship to their actual cover — and songs that hashed into the
    /// green range flashed a very obvious green while switching between the player
    /// panels. A grey placeholder is invisible when the real cover follows, which
    /// is the point.
    private var placeholder: some View {
        Color(uiColor: .secondarySystemFill)
    }
}
