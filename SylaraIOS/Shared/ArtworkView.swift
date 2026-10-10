import SwiftUI
import UIKit
import CoreImage

@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    private let images = NSCache<NSString, UIImage>()
    private let colors = NSCache<NSString, UIColor>()
    private let edgeColors = NSCache<NSString, UIColor>()
    private let blurredImages = NSCache<NSString, UIImage>()
    private let imageContext = CIContext(options: [.useSoftwareRenderer: false])
    private var artworkVersions: [UUID: String] = [:]

    func image(for song: Song) -> UIImage? {
        let key = cacheKey(for: song, prefix: "image")
        if let cached = images.object(forKey: key) {
            return cached
        }
        if let data = song.artworkData, let image = UIImage(data: data) {
            images.setObject(image, forKey: key)
            return image
        }
        if let mediaID = song.mediaLibraryID,
           let item = MediaLibraryService.mediaItem(withPersistentID: mediaID),
           let image = item.artwork?.image(at: CGSize(width: 900, height: 900)) {
            images.setObject(image, forKey: key)
            return image
        }
        return nil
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

    func topEdgeColor(for song: Song) -> UIColor? {
        edgeColor(for: song, topPortion: true)
    }

    func bottomEdgeColor(for song: Song) -> UIColor? {
        edgeColor(for: song, topPortion: false)
    }

    func remove(songID: UUID) {
        guard let version = artworkVersions.removeValue(forKey: songID) else { return }
        removeCacheEntries(for: songID, version: version)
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
        images.removeObject(forKey: "image-\(songID.uuidString)-\(version)" as NSString)
        colors.removeObject(forKey: "color-\(songID.uuidString)-\(version)" as NSString)
        edgeColors.removeObject(forKey: "edge-top-\(songID.uuidString)-\(version)" as NSString)
        edgeColors.removeObject(forKey: "edge-bottom-\(songID.uuidString)-\(version)" as NSString)
        blurredImages.removeObject(forKey: "blur-\(songID.uuidString)-\(version)" as NSString)
    }

    private func edgeColor(for song: Song, topPortion: Bool) -> UIColor? {
        let prefix = topPortion ? "edge-top" : "edge-bottom"
        let key = cacheKey(for: song, prefix: prefix)
        if let cached = edgeColors.object(forKey: key) {
            return cached
        }
        guard let image = image(for: song),
              let input = CIImage(image: image) else {
            return nil
        }
        let extent = input.extent
        let sampleHeight = max(1, extent.height * 0.14)
        let sampleY = topPortion
            ? extent.maxY - sampleHeight
            : extent.minY
        let sampleRect = CGRect(
            x: extent.minX,
            y: sampleY,
            width: extent.width,
            height: sampleHeight
        )
        guard let filter = CIFilter(
            name: "CIAreaAverage",
            parameters: [
                kCIInputImageKey: input,
                kCIInputExtentKey: CIVector(cgRect: sampleRect)
            ]
        ),
        let output = filter.outputImage else {
            return nil
        }

        var bitmap = [UInt8](repeating: 0, count: 4)
        bitmap.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            imageContext.render(
                output,
                toBitmap: baseAddress,
                rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }
        let color = UIColor(
            red: CGFloat(bitmap[0]) / 255,
            green: CGFloat(bitmap[1]) / 255,
            blue: CGFloat(bitmap[2]) / 255,
            alpha: 1
        )
        edgeColors.setObject(color, forKey: key)
        return color
    }
}

struct ArtworkView: View {
    let song: Song?
    var cornerRadius: CGFloat = 14
    var symbolScale: CGFloat = 0.28

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                placeholder
                if let song,
                   let image = ArtworkImageCache.shared.image(for: song) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: min(geometry.size.width, geometry.size.height) * symbolScale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var placeholder: some View {
        LinearGradient(
            colors: placeholderColors,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var placeholderColors: [Color] {
        guard let song else {
            return [Color.gray.opacity(0.42), Color.gray.opacity(0.18)]
        }
        let seed = stableSeed(song.title + song.artist + song.album)
        let hue = Double(seed % 360) / 360
        return [
            Color(hue: hue, saturation: 0.48, brightness: 0.78),
            Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.34, brightness: 0.42)
        ]
    }

    private func stableSeed(_ value: String) -> Int {
        value.unicodeScalars.reduce(7) { partial, scalar in
            (partial * 31 + Int(scalar.value)) & 0x7FFF_FFFF
        }
    }
}
