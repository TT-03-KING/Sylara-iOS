import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    // v19: P3 布局不变（封面顶对齐、底部 300 镜像倒影），但底部补区的模糊
    // 从「分档取整段同一个 sigma」改为**逐行连续线性**增大（相邻两级之间
    // 线性交叉混合），不再是"一块一个值"的阶梯。
    // 版本号变化让旧的预览/视频缓存全部重建。
    static let rendererVersion = "v19"

    /// 锁屏静态封面（无动态视频时的全屏图）的请求边长。
    /// 系统全屏请求 1284×1712 的 3:4 资源；取 2048 对齐网易云 CDN 的
    /// ?param=2048 上限。锁屏预热与解码必须用同一个值，否则缓存 key 不匹配。
    static let lockScreenArtworkSide: CGFloat = 2048

    /// 锁屏 3:4 布局（P3）几何参数：
    /// - 1:1 封面放大 `tallCoverScale`(1.10) → 1412×1412，水平居中裁到 1284 宽
    ///   （左右各裁 64px ≈ 5%），**顶部贴齐**占 1284×1412；
    /// - 底部 300px 补区 = 封面底部 300 行**镜像翻转**向下延伸，逐行梯度模糊：
    ///   贴封面处 sigma=0（无缝），越往下越糊，最远 sigma=`tallMirrorMaxSigma`(40)。
    static let tallCoverScale: CGFloat = 1.10
    static let tallMirrorMaxSigma: CGFloat = 40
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

    /// 按宽高比出静态帧：1:1 铺满方形；3:4 走 `tallStaticFrame`（P3 布局）。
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

    /// 锁屏 3:4 封面帧（P3 布局）：
    /// 1:1 封面放大 1.10 → 1412×1412，水平居中裁到 1284 宽（左右各裁 64px），
    /// **顶部贴齐**占 1284×1412，底部 300px 是镜像倒影补区：取封面底部 300 行
    /// 垂直翻转（贴封面第一行 = 封面最底行，无缝）后逐行连续梯度模糊
    /// （每行 sigma 线性增大 0→40，行间在相邻模糊级之间线性混合）。
    /// 与 `MotionCoverService.renderTallMotion` 的逐帧合成使用同一套参数，
    /// 保证 preview 与视频首帧一致。
    nonisolated static func tallStaticFrame(from image: CGImage) -> CGImage? {
        let canvas = AnimatedArtworkAspect.tall.videoSize
        let width = Int(canvas.width.rounded())
        let height = Int(canvas.height.rounded())
        let side = Int((canvas.width * AnimatedArtworkAspect.tallCoverScale).rounded())
        let pad = height - side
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

        guard let bottomStrip = progressiveMirroredStrip(
                from: middle,
                width: width,
                sourceHeight: side,
                padHeight: pad,
                maxSigma: AnimatedArtworkAspect.tallMirrorMaxSigma,
                levels: AnimatedArtworkAspect.tallPaddingLevels
            ) else { return nil }

        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            UIImage(cgImage: middle).draw(in: CGRect(x: 0, y: 0, width: width, height: side))
            UIImage(cgImage: bottomStrip).draw(
                in: CGRect(x: 0, y: side, width: width, height: pad)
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

    /// 镜像倒影补区（P3）：从 `middle` 底部取 `padHeight` 行，**垂直翻转**后
    /// 贴在下方（第一行 = 封面最底行，与封面底边无缝），再逐行做梯度模糊：
    /// 贴封面处 sigma=0，越往下 sigma 越大（最远 `maxSigma`，不渐隐）。
    private nonisolated static func progressiveMirroredStrip(
        from middle: CGImage,
        width: Int,
        sourceHeight: Int,
        padHeight: Int,
        maxSigma: CGFloat,
        levels: Int
    ) -> CGImage? {
        guard width > 0, padHeight > 0, sourceHeight >= padHeight else { return nil }
        let bandRect = CGRect(
            x: 0,
            y: sourceHeight - padHeight,
            width: width,
            height: padHeight
        )
        guard let band = middle.cropping(to: bandRect) else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let stripSize = CGSize(width: width, height: padHeight)
        let flipped = UIGraphicsImageRenderer(size: stripSize, format: format).image { ctx in
            ctx.cgContext.translateBy(x: 0, y: CGFloat(padHeight))
            ctx.cgContext.scaleBy(x: 1, y: -1)
            UIImage(cgImage: band).draw(in: CGRect(origin: .zero, size: stripSize))
        }
        guard let flippedImage = flipped.cgImage else { return nil }
        return progressiveBlur(
            flippedImage,
            width: width,
            height: padHeight,
            maxSigma: maxSigma,
            levels: levels,
            seamAtBottom: false
        )
    }

    /// 连续梯度高斯模糊：沿条带方向 sigma 从 0 线性增大到 `maxSigma`。
    ///
    /// 只预生成 `levels + 1` 张量化 sigma 的整条模糊图（缓存共用），然后
    /// **逐行**画：第 y 行按它真实的 sigma 落在哪两个相邻级之间，把两级的
    /// 该行按 t/(1-t) 线性混合（先画 A 行，再用 alpha=t 叠 B 行）。
    /// 这样 sigma 逐行连续变化，相邻级别之间不是阶跃——不再是“一块一个值”。
    ///
    /// `seamAtBottom = true` 表示无缝端在条带底部（越往上越糊）；
    /// `false` 表示无缝端在顶部（越往下越糊，底部倒影条走这个方向）。
    private nonisolated static func progressiveBlur(
        _ image: CGImage,
        width: Int,
        height: Int,
        maxSigma: CGFloat,
        levels: Int,
        seamAtBottom: Bool
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let stripSize = CGSize(width: width, height: height)
        let count = max(1, levels)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let extent = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let clamped = CIImage(cgImage: image).clampedToExtent()

        // 量化 sigma 级（0...count）→ 整条模糊图，按需生成并缓存。
        var cache: [Int: CGImage] = [:]
        var cacheMiss = Set<Int>()
        func levelImage(_ level: Int) -> CGImage? {
            let clampedLevel = min(count, max(0, level))
            if clampedLevel == 0 { return image }
            if let hit = cache[clampedLevel] { return hit }
            if cacheMiss.contains(clampedLevel) { return nil }
            let sigma = maxSigma * CGFloat(clampedLevel) / CGFloat(count)
            if let result = ciContext.createCGImage(
                clamped
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
                    .cropped(to: extent),
                from: extent
            ) {
                cache[clampedLevel] = result
                return result
            }
            cacheMiss.insert(clampedLevel)
            return nil
        }

        return UIGraphicsImageRenderer(size: stripSize, format: format).image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .none
            for y in 0..<height {
                let mid = (CGFloat(y) + 0.5) / CGFloat(height)
                let distance = seamAtBottom ? (1 - mid) : mid
                let position = distance * CGFloat(count)
                let lower = min(count - 1, max(0, Int(position.rounded(.down))))
                let t = position - CGFloat(lower)
                guard let a = levelImage(lower), let b = levelImage(lower + 1) else { continue }
                let rowRect = CGRect(x: 0, y: y, width: width, height: 1)
                guard let aRow = a.cropping(to: rowRect) else { continue }
                let drawRect = CGRect(x: 0, y: CGFloat(y), width: CGFloat(width), height: 1)
                UIImage(cgImage: aRow).draw(in: drawRect)
                if t > 0.001, let bRow = b.cropping(to: rowRect) {
                    cg.setAlpha(t)
                    UIImage(cgImage: bRow).draw(in: drawRect)
                    cg.setAlpha(1)
                }
            }
        }.cgImage
    }

    func videoURL(
        for songID: UUID,
        artworkKey: String,
        image: CGImage,
        aspect: AnimatedArtworkAspect
    ) async -> URL? {
        // 缓存键带图片边长：600/900 小图生成的静态循环视频不能顶替 2048 的，
        // 否则后面即使拿到 2048 封面也会命中旧的小图视频（锁屏一直糊）。
        let imageSide = max(image.width, image.height)
        let key = "\(songID.uuidString)-\(aspect.rawValue)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion)-\(imageSide)"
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

        let task = Task.detached(priority: .userInitiated) {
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
