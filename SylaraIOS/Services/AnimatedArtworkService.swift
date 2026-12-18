import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    // v16: 锁屏 3:4 布局改为 29 方案——1:1 封面放大 1.10（水平裁掉左右各 5%），
    // 上下各补 150px「渐变磨砂」补区（贴封面处清晰、越远越糊，无分割线）。
    // 版本号变化让旧的预览/视频缓存全部重建。
    static let rendererVersion = "v16"

    /// 锁屏静态封面（无动态视频时的全屏图）的请求边长。
    /// 系统全屏请求 1284×1712 的 3:4 资源；取 2048 对齐网易云 CDN 的
    /// ?param=2048 上限。锁屏预热与解码必须用同一个值，否则缓存 key 不匹配。
    static let lockScreenArtworkSide: CGFloat = 2048

    /// 锁屏 3:4 布局（29 方案）几何参数：
    /// - 1:1 封面放大 `tallCoverScale`(1.10) → 1412×1412，水平居中裁到 1284 宽
    ///   （左右各裁 64px ≈ 5%），垂直居中占 150..1562；
    /// - 上下各 150px 补区取自封面顶部/底部 300 行缩放到 150 行，逐行渐变模糊：
    ///   贴封面处 sigma=0（无缝），越远越糊，最远 sigma=`tallPaddingMaxSigma`(20)。
    static let tallCoverScale: CGFloat = 1.10
    static let tallPaddingBandHeight: Int = 300
    static let tallPaddingMaxSigma: CGFloat = 20
    static let tallPaddingLevels: Int = 24

    var videoSize: CGSize {
        switch self {
        case .square:
            return CGSize(width: 720, height: 720)
        case .tall:
            // 系统在 iPhone 14 Pro 锁屏上请求的精确尺寸（真机实测）。
            return CGSize(width: 1284, height: 1712)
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
        guard let frame = staticFrame(from: image, aspect: aspect) else {
            return nil
        }
        return UIImage(cgImage: frame)
    }

    /// 按宽高比出静态帧：1:1 铺满方形；3:4 走 `tallStaticFrame`（29 布局）。
    nonisolated static func staticFrame(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> CGImage? {
        switch aspect {
        case .square:
            return squareFrame(from: image, size: aspect.videoSize)
        case .tall:
            return tallStaticFrame(from: image)
        }
    }

    private nonisolated static func squareFrame(
        from image: CGImage,
        size: CGSize
    ) -> CGImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            drawAspectFill(image, in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    /// 锁屏 3:4 封面帧（29 布局）：
    /// 1:1 封面放大 1.10 → 1412×1412，水平居中裁到 1284 宽（左右各裁 64px）；
    /// 垂直居中占 1284×1412，上下各 150px 是渐变磨砂补区（贴封面处清晰、
    /// 越远越糊）。与 `MotionCoverService.renderTallMotion` 的逐帧合成使用
    /// 同一套参数，保证 preview 与视频首帧一致。
    nonisolated static func tallStaticFrame(from image: CGImage) -> CGImage? {
        let canvas = AnimatedArtworkAspect.tall.videoSize
        let width = Int(canvas.width.rounded())
        let height = Int(canvas.height.rounded())
        let side = Int((canvas.width * AnimatedArtworkAspect.tallCoverScale).rounded())
        let pad = (height - side) / 2
        guard width > 0, height > 0, side > 0, pad > 0 else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let scaled = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format
        ).image { _ in
            drawAspectFill(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        guard let scaledImage = scaled.cgImage else { return nil }
        let cropX = (side - width) / 2
        guard let middle = scaledImage.cropping(
            to: CGRect(x: cropX, y: 0, width: width, height: side)
        ) else { return nil }

        guard let topStrip = progressivePaddingStrip(
                from: middle,
                width: width,
                sourceHeight: side,
                padHeight: pad,
                bandHeight: AnimatedArtworkAspect.tallPaddingBandHeight,
                maxSigma: AnimatedArtworkAspect.tallPaddingMaxSigma,
                fromTop: true
            ),
            let bottomStrip = progressivePaddingStrip(
                from: middle,
                width: width,
                sourceHeight: side,
                padHeight: pad,
                bandHeight: AnimatedArtworkAspect.tallPaddingBandHeight,
                maxSigma: AnimatedArtworkAspect.tallPaddingMaxSigma,
                fromTop: false
            ) else { return nil }

        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            UIImage(cgImage: topStrip).draw(in: CGRect(x: 0, y: 0, width: width, height: pad))
            UIImage(cgImage: middle).draw(in: CGRect(x: 0, y: pad, width: width, height: side))
            UIImage(cgImage: bottomStrip).draw(
                in: CGRect(x: 0, y: pad + side, width: width, height: pad)
            )
        }.cgImage
    }

    private nonisolated static func drawAspectFill(_ image: CGImage, in rect: CGRect) {
        let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let drawRect = CGRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        UIImage(cgImage: image).draw(in: drawRect)
    }

    /// 渐变磨砂补区：从 `middle` 顶部（或底部）取 `bandHeight` 行，缩到补区
    /// 高度 `padHeight` 后垂直翻转（贴封面行取自封面边缘、远端行取更深的
    /// 内容），再按行做渐变模糊：贴封面端 sigma=0（与封面边界无缝），越远
    /// sigma 越大（最大 `maxSigma`）。分 `levels` 档量化，避免逐行全图模糊。
    private nonisolated static func progressivePaddingStrip(
        from middle: CGImage,
        width: Int,
        sourceHeight: Int,
        padHeight: Int,
        bandHeight: Int,
        maxSigma: CGFloat,
        fromTop: Bool
    ) -> CGImage? {
        let bandRows = min(bandHeight, sourceHeight)
        guard bandRows > 0, padHeight > 0, width > 0 else { return nil }
        let bandRect = fromTop
            ? CGRect(x: 0, y: 0, width: width, height: bandRows)
            : CGRect(x: 0, y: sourceHeight - bandRows, width: width, height: bandRows)
        guard let band = middle.cropping(to: bandRect) else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let stripSize = CGSize(width: width, height: padHeight)
        let resized = UIGraphicsImageRenderer(size: stripSize, format: format).image { _ in
            UIImage(cgImage: band).draw(in: CGRect(origin: .zero, size: stripSize))
        }
        guard let resizedImage = resized.cgImage else { return nil }

        let flipped = UIGraphicsImageRenderer(size: stripSize, format: format).image { ctx in
            ctx.cgContext.translateBy(x: 0, y: CGFloat(padHeight))
            ctx.cgContext.scaleBy(x: 1, y: -1)
            UIImage(cgImage: resizedImage).draw(in: CGRect(origin: .zero, size: stripSize))
        }
        guard let flippedImage = flipped.cgImage else { return nil }

        let levels = max(1, AnimatedArtworkAspect.tallPaddingLevels)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let extent = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(padHeight))
        let clamped = CIImage(cgImage: flippedImage).clampedToExtent()

        return UIGraphicsImageRenderer(size: stripSize, format: format).image { ctx in
            for level in 0..<levels {
                let y0 = CGFloat(level) * CGFloat(padHeight) / CGFloat(levels)
                let y1 = CGFloat(level + 1) * CGFloat(padHeight) / CGFloat(levels)
                let mid = (y0 + y1) / 2 / CGFloat(padHeight)
                // 距封面端的归一化距离：顶部补区远端在 y=0，贴封面在 y=padHeight-1。
                let distance = fromTop ? (1 - mid) : mid
                let sigma = maxSigma * distance
                let blurred: CGImage
                if sigma < 0.4 {
                    blurred = flippedImage
                } else if let image = ciContext.createCGImage(
                    clamped
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
                        .cropped(to: extent),
                    from: extent
                ) {
                    blurred = image
                } else {
                    continue
                }
                ctx.cgContext.saveGState()
                ctx.cgContext.clip(to: CGRect(x: 0, y: y0, width: CGFloat(width), height: y1 - y0))
                UIImage(cgImage: blurred).draw(in: CGRect(origin: .zero, size: stripSize))
                ctx.cgContext.restoreGState()
            }
        }.cgImage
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
                aspect: aspect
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
        aspect: AnimatedArtworkAspect
    ) async -> URL? {
        let size = aspect.videoSize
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
            guard let frameImage = staticFrame(from: image, aspect: aspect) else {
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

    private nonisolated static func isUsableVideoFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 1_024
    }
}
