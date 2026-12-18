import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    // v14: 上下主题色带改为由弱到强的渐变，消除与封面之间的色块割裂；
    // 羽化曲线仍为 3.5% / 3.5%，封面主体完整。升版让旧海报 / 3:4 合成
    // 视频 / 预览图全部重新生成，三者始终使用同一条曲线。
    static let rendererVersion = "v14"

    /// 3:4 锁屏封面的上下羽化高度（占封面高度比例）。
    ///
    /// 3.5% 只用于把封面边缘和主题色带之间的界线过渡柔和，不再大面积
    /// 吃进封面画面；封面主体完整保留。
    nonisolated static let tallTopMaskFraction: CGFloat = 0.035
    nonisolated static let tallBottomMaskFraction: CGFloat = 0.035

    var videoSize: CGSize {
        switch self {
        case .square:
            return CGSize(width: 720, height: 720)
        case .tall:
            return CGSize(width: 720, height: 960)
        }
    }
}

actor AnimatedArtworkService {
    static let shared = AnimatedArtworkService()

    private var generatedURLs: [String: URL] = [:]
    private var generationTasks: [String: Task<URL?, Never>] = [:]

    nonisolated static func previewImage(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> UIImage? {
        guard let frame = makeStaticFrame(from: image, size: aspect.videoSize) else {
            return nil
        }
        return UIImage(cgImage: frame)
    }

    func videoURL(
        for songID: UUID,
        artworkKey: String,
        image: CGImage,
        aspect: AnimatedArtworkAspect
    ) async -> URL? {
        let key = "\(songID.uuidString)-\(aspect.rawValue)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion)"
        if let cached = generatedURLs[key],
           Self.isUsableVideoFile(cached) {
            return cached
        }

        let destination = AppDirectories.animatedArtworkDirectory
            .appendingPathComponent("\(key).mp4")
        if Self.isUsableVideoFile(destination) {
            generatedURLs[key] = destination
            return destination
        }

        if let task = generationTasks[key] {
            return await task.value
        }

        let task = Task.detached(priority: .utility) {
            await Self.generateVideo(
                from: image,
                destination: destination,
                size: aspect.videoSize
            )
        }
        generationTasks[key] = task
        // `defer`, not a plain assignment: if this caller is cancelled while
        // awaiting, the line after the await would never run, leaving a finished
        // task in the map and pinning its captured cover image for the rest of
        // the session.
        defer { generationTasks[key] = nil }
        let url = await task.value
        if let url {
            generatedURLs[key] = url
        }
        return url
    }

    /// Cancels in-flight generations and deletes every rendered video. Waiting for
    /// the cancelled tasks matters: a detached encoder checks cancellation in its
    /// frame loop, but it must be allowed to unwind before the directory is
    /// removed or it could recreate the files just after the clear.
    func clearCache() async {
        let tasks = Array(generationTasks.values)
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            _ = await task.value
        }
        generationTasks.removeAll()
        generatedURLs.removeAll()

        let directory = AppDirectories.animatedArtworkDirectory
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private nonisolated static func generateVideo(
        from image: CGImage,
        destination: URL,
        size: CGSize
    ) async -> URL? {
        // The video is a still frame, so a short loop is enough. Encoding 180
        // frames per song cost about a second of CPU and made scrolling stutter
        // while a new song started.
        let frameRate: Int32 = 15
        let frameCount = 45

        do {
            AppLog.log("Animated artwork generation started: \(destination.lastPathComponent)")
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }

            let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
            let outputSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(size.width),
                AVVideoHeightKey: Int(size.height),
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_200_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: outputSettings
            )
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: Int(size.width),
                    kCVPixelBufferHeightKey as String: Int(size.height)
                ]
            )
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            guard writer.startWriting() else { return nil }
            writer.startSession(atSourceTime: .zero)
            guard let frameImage = makeStaticFrame(from: image, size: size) else {
                return nil
            }
            let renderContext = CIContext(options: [.useSoftwareRenderer: false])
            let videoColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
            guard let pool = adaptor.pixelBufferPool else { return nil }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else {
                return nil
            }
            drawFrame(
                frameImage,
                into: pixelBuffer,
                size: size,
                context: renderContext,
                colorSpace: videoColorSpace
            )

            for frame in 0..<frameCount {
                try Task.checkCancellation()
                // The encoder applies back pressure on slower devices. Polling
                // every millisecond spun the scheduler hard, so the wait backs
                // off and gives up rather than spinning forever if the encoder
                // never becomes ready.
                var spins = 0
                while !input.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    spins += 1
                    guard spins < 2_000 else {
                        AppLog.log("Animated artwork encoder stalled, aborting")
                        writer.cancelWriting()
                        try? FileManager.default.removeItem(at: destination)
                        return nil
                    }
                    let delay = spins < 50 ? 2 : 20
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                }
                let time = CMTime(
                    seconds: Double(frame) / Double(frameRate),
                    preferredTimescale: 600
                )
                guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                    return nil
                }
            }

            input.markAsFinished()
            await withCheckedContinuation { continuation in
                writer.finishWriting {
                    continuation.resume()
                }
            }
            guard writer.status == .completed else { return nil }
            AppLog.log("Animated artwork generation completed: \(destination.lastPathComponent)")
            return destination
        } catch {
            AppLog.log("Animated artwork generation failed: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    private nonisolated static func drawFrame(
        _ image: CGImage,
        into pixelBuffer: CVPixelBuffer,
        size: CGSize,
        context: CIContext,
        colorSpace: CGColorSpace
    ) {
        context.render(
            CIImage(cgImage: image),
            to: pixelBuffer,
            bounds: CGRect(origin: .zero, size: size),
            colorSpace: colorSpace
        )
    }

    private nonisolated static func makeStaticFrame(
        from image: CGImage,
        size: CGSize
    ) -> CGImage? {
        let imageAspect = CGFloat(image.width) / max(CGFloat(image.height), 1)
        let coverHeight = max(
            1,
            (size.width / max(imageAspect, 0.01)).rounded(.down)
        )
        let coverY = ((size.height - coverHeight) / 2).rounded(.down)
        let coverRect = CGRect(
            x: 0,
            y: coverY,
            width: size.width,
            height: coverHeight
        )
        let topHeight = max(0, coverRect.minY)
        let bottomHeight = max(0, size.height - coverRect.maxY)
        let topMaskHeight = topHeight > 0
            ? coverRect.height * AnimatedArtworkAspect.tallTopMaskFraction
            : 0
        let bottomMaskHeight = bottomHeight > 0
            ? coverRect.height * AnimatedArtworkAspect.tallBottomMaskFraction
            : 0
        let theme = lockScreenTheme(from: image)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let background: UIImage? = (topHeight > 0 || bottomHeight > 0)
            ? themeCanvas(
                size: size,
                coverRect: coverRect,
                topMaskHeight: topMaskHeight,
                bottomMaskHeight: bottomMaskHeight,
                topColor: theme.top,
                bottomColor: theme.bottom
            )
            : nil
        let coverLayer = makeCoverLayer(
            from: image,
            size: size,
            coverRect: coverRect,
            topMaskHeight: topMaskHeight,
            bottomMaskHeight: bottomMaskHeight
        )
        return makeFinalFrame(
            background: background,
            coverLayer: coverLayer,
            size: size,
            format: format
        )
    }

    /// 从封面提取锁屏用的上下主题色。
    ///
    /// 不再用"边缘色 × 0.26~0.34 压暗"——那会把任何封面都压成近黑色，锁屏
    /// 上下看起来像盖了一层黑罩。现在的规则：
    /// - 顶部：整张封面里最有存在感的高饱和色（色相直方图按 饱和度×亮度
    ///   加权；中性/黑白占绝大多数时退回中性色）。保留/略提饱和度，亮度
    ///   落在明亮区间——绿色封面取绿、黄色封面取黄。
    /// - 底部：若底部 45% 区域大部分是中性色（白边/文字区），就取该区域
    ///   的平均色（白就是白）；否则取底部主色；若与顶部同色系，改用整张
    ///   封面的第二主色，得到上下两个主题色（例如黄蓝封面上黄下蓝）。
    nonisolated static func lockScreenTheme(from image: CGImage) -> (top: UIColor, bottom: UIColor) {
        let side = 64
        guard let wholePixels = sampledPixels(from: image, side: side) else {
            return (
                UIColor(red: 0.30, green: 0.32, blue: 0.34, alpha: 1),
                UIColor(red: 0.42, green: 0.40, blue: 0.38, alpha: 1)
            )
        }
        let whole = themeStats(pixels: wholePixels, side: side)

        // 底部 45% 区域：用 CGImage 裁切（图像坐标，原点在左上角）后单独
        // 采样，不依赖位图内存的行方向。
        let bottomStats: ThemeStats
        let cropY = CGFloat(image.height) * 0.55
        let cropHeight = CGFloat(image.height) * 0.45
        if cropHeight > 0,
           let bottomCrop = image.cropping(
               to: CGRect(x: 0, y: cropY, width: CGFloat(image.width), height: cropHeight)
           ),
           let bottomPixels = sampledPixels(from: bottomCrop, side: 48) {
            bottomStats = themeStats(pixels: bottomPixels, side: 48)
        } else {
            bottomStats = whole
        }

        let topBucket = whole.strongestBucket()
        let top: UIColor
        if let topBucket {
            top = vividThemeColor(from: whole.bucketColor(topBucket))
        } else {
            top = neutralThemeColor(from: whole.neutralColor)
        }

        let bottom: UIColor
        if bottomStats.neutralShare >= 0.55 {
            bottom = neutralThemeColor(from: bottomStats.neutralColor)
        } else if let bottomBucket = bottomStats.strongestBucket() {
            if let topBucket, bottomBucket == topBucket,
               let secondary = whole.strongestBucket(excluding: topBucket) {
                bottom = vividThemeColor(from: whole.bucketColor(secondary))
            } else {
                bottom = vividThemeColor(from: bottomStats.bucketColor(bottomBucket))
            }
        } else if let topBucket,
                  let secondary = whole.strongestBucket(excluding: topBucket) {
            bottom = vividThemeColor(from: whole.bucketColor(secondary))
        } else {
            bottom = neutralThemeColor(from: bottomStats.neutralColor)
        }
        return (top, bottom)
    }

    // MARK: - 主题色采样

    private struct ThemeStats {
        var pixelCount = 0
        var neutralCount = 0
        var neutralR: CGFloat = 0
        var neutralG: CGFloat = 0
        var neutralB: CGFloat = 0
        /// 12 个 30° 色相桶：饱和度×亮度加权
        var weights = [CGFloat](repeating: 0, count: 12)
        var sumR = [CGFloat](repeating: 0, count: 12)
        var sumG = [CGFloat](repeating: 0, count: 12)
        var sumB = [CGFloat](repeating: 0, count: 12)

        var neutralShare: CGFloat {
            pixelCount > 0 ? CGFloat(neutralCount) / CGFloat(pixelCount) : 1
        }

        var neutralColor: (r: CGFloat, g: CGFloat, b: CGFloat) {
            guard neutralCount > 0 else { return (0.5, 0.5, 0.5) }
            let count = CGFloat(neutralCount)
            return (neutralR / count, neutralG / count, neutralB / count)
        }

        func strongestBucket(excluding: Int? = nil) -> Int? {
            var best: Int?
            var bestWeight: CGFloat = 0
            for index in weights.indices where index != excluding {
                if weights[index] > bestWeight {
                    bestWeight = weights[index]
                    best = index
                }
            }
            // 至少占采样总权重的一小部分，避免把零星高饱和像素（小字、logo）
            // 当主题色。
            guard let best, bestWeight >= CGFloat(pixelCount) * 0.04 else { return nil }
            return best
        }

        func bucketColor(_ index: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            let weight = max(weights[index], 0.0001)
            return (sumR[index] / weight, sumG[index] / weight, sumB[index] / weight)
        }
    }

    private nonisolated static func sampledPixels(from image: CGImage, side: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: &pixels,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels
    }

    private nonisolated static func themeStats(pixels: [UInt8], side: Int) -> ThemeStats {
        var stats = ThemeStats()
        let pixelCount = side * side
        for index in 0..<pixelCount {
            let offset = index * 4
            let r = CGFloat(pixels[offset]) / 255
            let g = CGFloat(pixels[offset + 1]) / 255
            let b = CGFloat(pixels[offset + 2]) / 255
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let saturation = maxC > 0 ? delta / maxC : 0
            let brightness = maxC
            stats.pixelCount += 1
            if saturation < 0.22 || brightness < 0.18 {
                stats.neutralCount += 1
                stats.neutralR += r
                stats.neutralG += g
                stats.neutralB += b
                continue
            }
            var hue: CGFloat = 0
            if delta > 0 {
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                } else if maxC == g {
                    hue = (b - r) / delta + 2
                } else {
                    hue = (r - g) / delta + 4
                }
                hue *= 60
                if hue < 0 { hue += 360 }
            }
            let bucket = min(11, max(0, Int(hue / 30)))
            let weight = saturation * brightness + 0.05
            stats.weights[bucket] += weight
            stats.sumR[bucket] += r * weight
            stats.sumG[bucket] += g * weight
            stats.sumB[bucket] += b * weight
        }
        return stats
    }

    private nonisolated static func vividThemeColor(
        from rgb: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> UIColor {
        let base = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        guard base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil) else {
            return base
        }
        return UIColor(
            hue: hue,
            saturation: min(0.95, max(0.32, saturation * 1.08)),
            brightness: min(0.90, max(0.52, brightness)),
            alpha: 1
        )
    }

    private nonisolated static func neutralThemeColor(
        from rgb: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> UIColor {
        let base = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        guard base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil) else {
            return base
        }
        if saturation < 0.14 {
            // 白边/浅灰保留本来亮度（白就是白），只把过暗的中性色抬起来，
            // 避免又变成一层黑罩。
            return UIColor(white: min(0.96, max(0.58, brightness)), alpha: 1)
        }
        return UIColor(
            hue: hue,
            saturation: min(0.8, saturation),
            brightness: min(0.94, max(0.58, brightness)),
            alpha: 1
        )
    }

    /// 把主题色按亮度系数压暗，色相与饱和度比例不变。
    ///
    /// 上下留白的边缘用压暗主题色而不是黑色：黑色会让照片背景变成一条死黑带，
    /// 和封面的暖色接不上；同色相压暗则保持整体色调统一，越靠近封面越亮。
    private nonisolated static func dimmed(_ color: UIColor, brightness factor: CGFloat) -> UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return color }
        let k = max(0, min(1, factor))
        return UIColor(red: red * k, green: green * k, blue: blue * k, alpha: alpha)
    }

    /// 锁屏封面的主题色画布。
    ///
    /// v13 时上下留白是两条**纯色带**（0→topEnd 恒为 topColor、bottomStart→1
    /// 恒为 bottomColor），和封面主体的亮度落差很大，看起来像两条色块硬贴在
    /// 照片上下——这就是“割裂”。现在改为从屏幕边缘到封面由弱到强的渐变：
    /// 两端只做轻微压暗（80%→90%→100%），全程保持封面同色相、强度贴近封面，
    /// 既不发黑也不跳色，正好接住封面按羽化曲线淡出的边缘。
    ///
    /// 注意弱端不能压太狠：色相再对，一旦压到接近黑，强弱两端看起来就一样了，
    /// 渐变等于白做——这是实际渲染图发现的坑。
    ///
    /// 这条曲线被静态海报、锁屏预览图、3:4 动态合成视频三处共用，改这里即可
    /// 三处同步；配合 rendererVersion 升版让旧缓存全部失效。
    nonisolated static func themeCanvas(
        size: CGSize,
        coverRect: CGRect,
        topMaskHeight: CGFloat,
        bottomMaskHeight: CGFloat,
        topColor: UIColor,
        bottomColor: UIColor
    ) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let height = max(size.height, 1)
        let topEnd = min(size.height, coverRect.minY + topMaskHeight)
        let bottomStart = max(0, coverRect.maxY - bottomMaskHeight)
        // 弱端只压到 80% 亮度：仍是可辨识的封面同色相，不会黑到看不见变化。
        // 用户要的是“和封面主题色强度一致”的柔和起伏，不是压暗成黑带——
        // 黑色端无论强弱都看不出区别，反而又变回一条色块。
        let edgeBrightness: CGFloat = 0.80
        var stops: [(CGFloat, UIColor)] = []
        func add(_ location: CGFloat, _ color: UIColor) {
            let clamped = max(0, min(1, location))
            if let last = stops.last, clamped <= last.0 + 0.0001 {
                stops[stops.count - 1] = (last.0, color)
                return
            }
            stops.append((clamped, color))
        }
        add(0, dimmed(topColor, brightness: edgeBrightness))
        add(min(topEnd, height) / height * 0.55, dimmed(topColor, brightness: 0.90))
        add(topEnd / height, topColor)
        add(bottomStart / height, bottomColor)
        add(bottomStart / height + (1 - bottomStart / height) * 0.45, dimmed(bottomColor, brightness: 0.90))
        add(1, dimmed(bottomColor, brightness: edgeBrightness))
        let locations = stops.map { $0.0 }
        let colors = stops.map { $0.1.cgColor } as CFArray
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            guard let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: locations
            ) else { return }
            context.cgContext.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: size.height),
                options: []
            )
        }
    }

    private nonisolated static func makeCoverLayer(
        from image: CGImage,
        size: CGSize,
        coverRect: CGRect,
        topMaskHeight: CGFloat,
        bottomMaskHeight: CGFloat
    ) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIImage(cgImage: image).draw(in: coverRect)
            guard topMaskHeight > 0, bottomMaskHeight > 0 else { return }

            context.cgContext.setBlendMode(.destinationIn)
            let coverTop = min(max(0, coverRect.minY), size.height)
            let coverBottom = min(size.height, max(coverTop, coverRect.maxY))
            let topEnd = min(size.height, coverTop + topMaskHeight)
            let bottomStart = max(topEnd, coverBottom - bottomMaskHeight)
            // Long, evenly stepped ramps so the cover dissolves into the blur
            // instead of ending at a visible edge.
            let locations = [
                coverTop / size.height,
                (coverTop + topMaskHeight * 0.18) / size.height,
                (coverTop + topMaskHeight * 0.40) / size.height,
                (coverTop + topMaskHeight * 0.66) / size.height,
                (coverTop + topMaskHeight * 0.88) / size.height,
                topEnd / size.height,
                bottomStart / size.height,
                (bottomStart + bottomMaskHeight * 0.12) / size.height,
                (bottomStart + bottomMaskHeight * 0.34) / size.height,
                (bottomStart + bottomMaskHeight * 0.60) / size.height,
                (bottomStart + bottomMaskHeight * 0.82) / size.height,
                coverBottom / size.height
            ]
            let colors = [
                UIColor.white.withAlphaComponent(0).cgColor,
                UIColor.white.withAlphaComponent(0.08).cgColor,
                UIColor.white.withAlphaComponent(0.26).cgColor,
                UIColor.white.withAlphaComponent(0.54).cgColor,
                UIColor.white.withAlphaComponent(0.80).cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.white.withAlphaComponent(0.80).cgColor,
                UIColor.white.withAlphaComponent(0.54).cgColor,
                UIColor.white.withAlphaComponent(0.26).cgColor,
                UIColor.white.withAlphaComponent(0.08).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor
            ]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: locations
            ) {
                context.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: 0, y: size.height),
                    options: []
                )
            }
        }
    }

    private nonisolated static func makeFinalFrame(
        background: UIImage?,
        coverLayer: UIImage?,
        size: CGSize,
        format: UIGraphicsImageRendererFormat
    ) -> CGImage? {
        UIGraphicsImageRenderer(size: size, format: format).image { _ in
            background?.draw(in: CGRect(origin: .zero, size: size))
            coverLayer?.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    private nonisolated static func isUsableVideoFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 1_024
    }
}
