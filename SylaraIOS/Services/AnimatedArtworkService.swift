import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    /// Part of both the in-memory key and the on-disk file name. Bump this
    /// whenever the rendered look changes; otherwise every device keeps
    /// replaying the old cached video.
    static let rendererVersion = "v10"

    var videoSize: CGSize {
        switch self {
        case .square:
            return CGSize(width: 720, height: 720)
        case .tall:
            return CGSize(width: 720, height: 960)
        }
    }

    fileprivate var isTall: Bool { self == .tall }
}

/// Renders the iOS 26 lock-screen animated artwork.
///
/// The clip is a seamless eight-second loop: the blurred surround drifts and
/// breathes, two soft colour washes orbit behind the cover, and the artwork
/// itself scales and drifts by roughly one percent. The still preview uses the
/// same composition, so the lock screen does not jump when the video takes
/// over.
actor AnimatedArtworkService {
    static let shared = AnimatedArtworkService()

    /// 96 frames at 12 fps. The motion is slow enough that 12 fps is
    /// indistinguishable from 30, while keeping generation cheap.
    private static let frameCount = 96
    private static let frameRate: Int32 = 12

    private var generatedURLs: [String: URL] = [:]
    private var generationTasks: [String: Task<URL?, Never>] = [:]
    private var didPruneStaleFiles = false

    nonisolated static func previewImage(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> UIImage? {
        guard let composition = makeComposition(from: image, aspect: aspect),
              let frame = renderFrame(composition: composition, progress: 0.18) else {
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
        pruneStaleFilesIfNeeded()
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

    /// Videos rendered by an older look are never requested again, so they are
    /// deleted once per launch instead of quietly filling the cache.
    private func pruneStaleFilesIfNeeded() {
        guard !didPruneStaleFiles else { return }
        didPruneStaleFiles = true

        let directory = AppDirectories.animatedArtworkDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        let suffix = "-\(AnimatedArtworkAspect.rendererVersion)"
        for file in files where file.pathExtension == "mp4" {
            guard !file.deletingPathExtension().lastPathComponent.hasSuffix(suffix) else {
                continue
            }
            try? FileManager.default.removeItem(at: file)
        }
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

    // MARK: - Encoding

    private nonisolated static func generateVideo(
        from image: CGImage,
        destination: URL,
        aspect: AnimatedArtworkAspect
    ) async -> URL? {
        let size = aspect.videoSize

        do {
            AppLog.log("Animated artwork generation started: \(destination.lastPathComponent)")
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }

            // Everything expensive (blur, mask ramp, colour sampling) happens
            // once here. The frame loop only composites prebuilt layers.
            guard let composition = makeComposition(from: image, aspect: aspect) else {
                return nil
            }

            let frameFormat = UIGraphicsImageRendererFormat.default()
            frameFormat.scale = 1
            frameFormat.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: frameFormat)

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
                    AVVideoAverageBitRateKey: 3_200_000,
                    AVVideoExpectedSourceFrameRateKey: Int(frameRate),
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
            guard let pool = adaptor.pixelBufferPool else {
                writer.cancelWriting()
                return nil
            }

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

                guard let frameImage = renderFrame(
                    composition: composition,
                    progress: Double(frame) / Double(frameCount),
                    renderer: renderer
                ) else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: destination)
                    return nil
                }

                var pixelBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                      let pixelBuffer,
                      fill(pixelBuffer, with: frameImage, size: size) else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: destination)
                    return nil
                }

                let time = CMTime(
                    value: CMTimeValue(frame),
                    timescale: frameRate
                )
                guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: destination)
                    return nil
                }
            }

            try Task.checkCancellation()
            input.markAsFinished()
            await withCheckedContinuation { continuation in
                writer.finishWriting {
                    continuation.resume()
                }
            }
            guard writer.status == .completed else {
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
            AppLog.log("Animated artwork generation completed: \(destination.lastPathComponent)")
            return destination
        } catch {
            AppLog.log("Animated artwork generation failed: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    private nonisolated static func fill(
        _ pixelBuffer: CVPixelBuffer,
        with image: CGImage,
        size: CGSize
    ) -> Bool {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return false
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: baseAddress,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        return true
    }

    // MARK: - Composition

    private struct Composition {
        let size: CGSize
        let background: UIImage?
        let cover: UIImage
        let coverRect: CGRect
        let glowTop: UIColor
        let glowBottom: UIColor
        let bokehNear: UIImage?
        let bokehFar: UIImage?
        let tall: Bool
    }

    private nonisolated static func makeComposition(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> Composition? {
        let size = aspect.videoSize
        let imageAspect = CGFloat(image.width) / max(CGFloat(image.height), 1)
        let coverHeight = min(
            size.height,
            max(1, (size.width / max(imageAspect, 0.01)).rounded(.down))
        )
        let coverRect = CGRect(
            x: 0,
            y: ((size.height - coverHeight) / 2).rounded(.down),
            width: size.width,
            height: coverHeight
        )
        // Short dissolves: 16% of the cover used to disappear into the blur,
        // which cut a wide, soft band out of the artwork.
        let topMaskHeight = coverRect.minY > 0 ? coverRect.height * 0.075 : 0
        let bottomMaskHeight = coverRect.maxY < size.height ? coverRect.height * 0.10 : 0

        guard let cover = makeCoverLayer(
            from: image,
            size: size,
            coverRect: coverRect,
            topMaskHeight: topMaskHeight,
            bottomMaskHeight: bottomMaskHeight
        ) else {
            return nil
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let topColor = edgeColor(from: image, topPortion: true, context: ciContext)
        let bottomColor = edgeColor(from: image, topPortion: false, context: ciContext)
        let hasSurround = coverRect.minY > 1 || coverRect.maxY < size.height - 1
        let background = hasSurround
            ? makeAmbientBackground(from: image, size: size, context: ciContext)
            : nil
        let bokehNear = hasSurround
            ? makeBokehLayer(
                size: size,
                count: 26,
                seed: 0x51_7A_9E,
                maxRadius: 0.030,
                alpha: 0.12
            )
            : nil
        let bokehFar = hasSurround
            ? makeBokehLayer(
                size: size,
                count: 12,
                seed: 0x2C_91_4D,
                maxRadius: 0.085,
                alpha: 0.05
            )
            : nil

        return Composition(
            size: size,
            background: background,
            cover: cover,
            coverRect: coverRect,
            glowTop: vivid(topColor),
            glowBottom: vivid(bottomColor),
            bokehNear: bokehNear,
            bokehFar: bokehFar,
            tall: aspect.isTall
        )
    }

    private nonisolated static func renderFrame(
        composition: Composition,
        progress: Double
    ) -> CGImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return renderFrame(
            composition: composition,
            progress: progress,
            renderer: UIGraphicsImageRenderer(size: composition.size, format: format)
        )
    }

    private nonisolated static func renderFrame(
        composition: Composition,
        progress: Double,
        renderer: UIGraphicsImageRenderer
    ) -> CGImage? {
        let size = composition.size
        let phase = progress * .pi * 2

        return renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(origin: .zero, size: size))

            // The surround drifts and zooms in a slow, never-reversing circle:
            // every term is periodic over one loop, so the last frame flows
            // straight back into the first one.
            if let background = composition.background {
                let zoom = 1.10 + 0.022 * sin(phase + 0.6)
                let width = size.width * zoom
                let height = size.height * zoom
                let dx = size.width * (0.009 * sin(phase + 1.2) + 0.004 * sin(2 * phase + 0.4))
                let dy = size.height * (0.011 * sin(phase + 2.1))
                background.draw(in: CGRect(
                    x: (size.width - width) / 2 + dx,
                    y: (size.height - height) / 2 + dy,
                    width: width,
                    height: height
                ))
            }

            // Two cover-derived washes orbit behind the artwork, so the
            // blurred area is never a flat slab of colour.
            drawGlow(
                in: context,
                color: composition.glowTop,
                center: CGPoint(
                    x: size.width * (0.5 + 0.24 * cos(phase + 0.4)),
                    y: size.height * (0.30 + 0.05 * sin(phase + 1.0))
                ),
                radius: size.width * 0.62,
                alpha: 0.10 + 0.05 * (0.5 + 0.5 * sin(phase + 1.7))
            )
            drawGlow(
                in: context,
                color: composition.glowBottom,
                center: CGPoint(
                    x: size.width * (0.5 - 0.20 * cos(phase + 0.9)),
                    y: size.height * (0.72 + 0.05 * sin(phase + 2.4))
                ),
                radius: size.width * 0.55,
                alpha: 0.08 + 0.04 * (0.5 - 0.5 * sin(phase + 1.1))
            )

            // Two prerecorded mote fields drift at different speeds, which
            // reads as depth in the blurred surround without costing a
            // gradient per particle per frame.
            if let bokehFar = composition.bokehFar {
                bokehFar.draw(in: CGRect(
                    x: -size.width * 0.10 + size.width * 0.016 * sin(phase + 1.3),
                    y: -size.height * 0.10 + size.height * 0.010 * cos(phase + 2.2),
                    width: size.width * 1.2,
                    height: size.height * 1.2
                ))
            }
            if let bokehNear = composition.bokehNear {
                bokehNear.draw(in: CGRect(
                    x: -size.width * 0.10 + size.width * 0.024 * sin(phase + 3.4),
                    y: -size.height * 0.10 + size.height * 0.016 * cos(phase + 1.1),
                    width: size.width * 1.2,
                    height: size.height * 1.2
                ))
            }

            // The artwork only breathes by about one percent and drifts a few
            // points: enough to feel alive, never enough to read as shaking.
            let coverScale = 1.004 + 0.022 * (0.5 - 0.5 * cos(phase + 0.35))
            let coverCenter = CGPoint(x: size.width / 2, y: composition.coverRect.midY)
            context.saveGState()
            context.translateBy(
                x: coverCenter.x + size.width * 0.005 * sin(phase + 0.8),
                y: coverCenter.y + size.height * 0.004 * sin(phase + 2.2)
            )
            context.scaleBy(x: coverScale, y: coverScale)
            context.translateBy(x: -coverCenter.x, y: -coverCenter.y)
            composition.cover.draw(in: CGRect(origin: .zero, size: size))
            context.restoreGState()

            // A band of reflected light crossing the artwork itself: the one
            // highlight that sits on top of the cover, like light moving over
            // a glossy print.
            drawSheen(in: context, size: size, progress: progress)

            drawVignette(in: context, size: size)
            drawScrims(in: context, size: size, tall: composition.tall)
        }.cgImage
    }

    /// A soft band of reflected light crossing the cover once per loop. The
    /// alpha envelope fades it in and out, so the loop point never shows a
    /// jump.
    private nonisolated static func drawSheen(
        in context: CGContext,
        size: CGSize,
        progress: Double
    ) {
        let strength = CGFloat(0.075 * sin(progress * .pi))
        guard strength > 0.002 else { return }

        let bandWidth = size.width * 0.72
        let centerX = -size.width * 0.45 + size.width * 1.9 * CGFloat(progress)

        context.saveGState()
        context.translateBy(x: centerX, y: size.height * 0.5)
        context.rotate(by: -0.32)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.white.withAlphaComponent(0).cgColor,
                UIColor.white.withAlphaComponent(strength).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor
            ] as CFArray,
            locations: [0, 0.5, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: -bandWidth / 2, y: 0),
                end: CGPoint(x: bandWidth / 2, y: 0),
                options: []
            )
        }
        context.restoreGState()
    }

    private nonisolated static func drawGlow(
        in context: CGContext,
        color: UIColor,
        center: CGPoint,
        radius: CGFloat,
        alpha: CGFloat
    ) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var baseAlpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &baseAlpha) else {
            return
        }
        let inner = UIColor(
            red: red,
            green: green,
            blue: blue,
            alpha: max(0, min(1, alpha))
        ).cgColor
        let outer = UIColor(red: red, green: green, blue: blue, alpha: 0).cgColor
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [inner, outer] as CFArray,
            locations: [0, 1]
        ) else {
            return
        }
        context.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: radius,
            options: []
        )
    }

    /// Pulls the eye to the centre of the cover and lets the corners fall away.
    private nonisolated static func drawVignette(
        in context: CGContext,
        size: CGSize
    ) {
        let colors = [
            UIColor.black.withAlphaComponent(0).cgColor,
            UIColor.black.withAlphaComponent(0).cgColor,
            UIColor.black.withAlphaComponent(0.30).cgColor
        ]
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: [0, 0.55, 1]
        ) else {
            return
        }
        let center = CGPoint(x: size.width / 2, y: size.height * 0.46)
        context.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: max(size.width, size.height) * 0.78,
            options: [.drawsAfterEndLocation]
        )
    }

    /// Keeps the lock screen clock and transport readable. The scrims stay
    /// static through the loop on purpose: moving text backgrounds look like
    /// flicker.
    private nonisolated static func drawScrims(
        in context: CGContext,
        size: CGSize,
        tall: Bool
    ) {
        let topHeight = size.height * (tall ? 0.24 : 0.16)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.black.withAlphaComponent(tall ? 0.30 : 0.22).cgColor,
                UIColor.black.withAlphaComponent(0).cgColor
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: .zero,
                end: CGPoint(x: 0, y: topHeight),
                options: []
            )
        }

        let bottomHeight = size.height * (tall ? 0.32 : 0.24)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.withAlphaComponent(tall ? 0.46 : 0.36).cgColor
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: size.height - bottomHeight),
                end: CGPoint(x: 0, y: size.height),
                options: []
            )
        }
    }

    // MARK: - Layers

    /// A heavily blurred, slightly desaturated copy of the cover. It is built
    /// once per video and then only transformed, never re-blurred per frame.
    private nonisolated static func makeAmbientBackground(
        from image: CGImage,
        size: CGSize,
        context: CIContext
    ) -> UIImage? {
        // Blur a small proxy and scale it up. A blur this heavy has no detail
        // worth keeping, and a 96 px source keeps the Core Image pass cheap
        // enough to run while a song is starting.
        let proxyWidth: CGFloat = 96
        let proxyHeight = max(1, (proxyWidth * size.height / size.width).rounded())
        let proxySize = CGSize(width: proxyWidth, height: proxyHeight)
        let proxyFormat = UIGraphicsImageRendererFormat.default()
        proxyFormat.scale = 1
        proxyFormat.opaque = true
        let proxy = UIGraphicsImageRenderer(size: proxySize, format: proxyFormat).image { _ in
            drawAspectFill(image, in: CGRect(origin: .zero, size: proxySize), overscan: 1.06)
        }
        guard let proxyImage = proxy.cgImage else { return nil }

        let input = CIImage(cgImage: proxyImage)
        let blurred = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 14)
            .cropped(to: input.extent)
            .applyingFilter(
                "CIColorControls",
                parameters: [
                    kCIInputSaturationKey: 1.35,
                    kCIInputBrightnessKey: -0.02,
                    kCIInputContrastKey: 1.05
                ]
            )
        guard let blurredImage = context.createCGImage(
            blurred,
            from: input.extent,
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        ) else {
            return nil
        }

        let overscan: CGFloat = 1.14
        let backdrop = CGSize(
            width: size.width * overscan,
            height: size.height * overscan
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: backdrop, format: format).image { rendererContext in
            rendererContext.cgContext.interpolationQuality = .high
            UIImage(cgImage: blurredImage).draw(in: CGRect(origin: .zero, size: backdrop))
            let context = rendererContext.cgContext
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [
                    UIColor.black.withAlphaComponent(0.34).cgColor,
                    UIColor.black.withAlphaComponent(0.12).cgColor,
                    UIColor.black.withAlphaComponent(0.46).cgColor
                ] as CFArray,
                locations: [0, 0.38, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: 0, y: backdrop.height),
                    options: []
                )
            }
        }
    }

    /// The cover with its top and bottom edges dissolving into the blur, so it
    /// never ends at a hard line. The alpha ramp is part of the layer, which
    /// means the frame loop gets it for the price of one `draw`.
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
        return UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            UIImage(cgImage: image).draw(in: coverRect)
            guard topMaskHeight > 0, bottomMaskHeight > 0 else { return }

            rendererContext.cgContext.setBlendMode(.destinationIn)
            let coverTop = min(max(0, coverRect.minY), size.height)
            let coverBottom = min(size.height, max(coverTop, coverRect.maxY))
            let topEnd = min(size.height, coverTop + topMaskHeight)
            let bottomStart = max(topEnd, coverBottom - bottomMaskHeight)
            // Smootherstep across the whole fade, so the cover dissolves into
            // the blur without a visible kink where the mask starts.
            let ramp = dissolveRamp(steps: 16)
            var locations: [CGFloat] = []
            var colors: [CGColor] = []
            for value in ramp {
                locations.append((coverTop + topMaskHeight * value) / size.height)
                colors.append(UIColor.white.withAlphaComponent(value).cgColor)
            }
            locations.append(bottomStart / size.height)
            colors.append(UIColor.white.cgColor)
            for value in ramp.reversed() {
                locations.append((coverBottom - bottomMaskHeight * value) / size.height)
                colors.append(UIColor.white.withAlphaComponent(value).cgColor)
            }
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: locations
            ) {
                rendererContext.cgContext.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: 0, y: size.height),
                    options: []
                )
            }
        }
    }

    private nonisolated static func drawAspectFill(
        _ image: CGImage,
        in rect: CGRect,
        overscan: CGFloat
    ) {
        let sourceAspect = CGFloat(image.width) / max(CGFloat(image.height), 1)
        let targetAspect = rect.width / max(rect.height, 1)
        var drawRect = rect
        if sourceAspect > targetAspect {
            drawRect.size.width = rect.height * sourceAspect
            drawRect.origin.x = rect.midX - drawRect.width / 2
        } else {
            drawRect.size.height = rect.width / max(sourceAspect, 0.01)
            drawRect.origin.y = rect.midY - drawRect.height / 2
        }
        if overscan != 1 {
            let width = drawRect.width * overscan
            let height = drawRect.height * overscan
            drawRect = CGRect(
                x: drawRect.midX - width / 2,
                y: drawRect.midY - height / 2,
                width: width,
                height: height
            )
        }
        UIImage(cgImage: image).draw(in: drawRect)
    }

    /// Smootherstep ramp used by the cover dissolve. A handful of evenly spaced
    /// stops left a perceptible kink where the fade began; the same short
    /// distance spent on this curve reads as a seamless blend.
    private nonisolated static func dissolveRamp(steps: Int = 16) -> [CGFloat] {
        (0...steps).map { index in
            let t = CGFloat(index) / CGFloat(steps)
            return t * t * t * (t * (t * 6 - 15) + 10)
        }
    }

    /// A prerecorded field of soft light motes. Drawing it as a texture costs
    /// one `draw` per frame instead of a gradient per particle per frame.
    private nonisolated static func makeBokehLayer(
        size: CGSize,
        count: Int,
        seed: UInt64,
        maxRadius: CGFloat,
        alpha: CGFloat
    ) -> UIImage? {
        // Half resolution is plenty for out-of-focus dots and keeps the extra
        // layer from adding megabytes to each composition.
        let layerScale: CGFloat = 0.5
        let layerSize = CGSize(
            width: size.width * 1.2 * layerScale,
            height: size.height * 1.2 * layerScale
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        var generator = SeededGenerator(seed: seed)
        return UIGraphicsImageRenderer(size: layerSize, format: format).image { rendererContext in
            let context = rendererContext.cgContext
            for _ in 0..<count {
                let center = CGPoint(
                    x: CGFloat.random(in: 0...layerSize.width, using: &generator),
                    y: CGFloat.random(in: 0...layerSize.height, using: &generator)
                )
                let radius = CGFloat.random(
                    in: layerSize.width * 0.004...layerSize.width * maxRadius,
                    using: &generator
                )
                let strength = alpha * CGFloat.random(in: 0.35...1, using: &generator)
                guard let gradient = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(),
                    colors: [
                        UIColor.white.withAlphaComponent(strength).cgColor,
                        UIColor.white.withAlphaComponent(0).cgColor
                    ] as CFArray,
                    locations: [0, 1]
                ) else {
                    continue
                }
                context.drawRadialGradient(
                    gradient,
                    startCenter: center,
                    startRadius: 0,
                    endCenter: center,
                    endRadius: radius,
                    options: []
                )
            }
        }
    }

    /// Deterministic source for the mote field, so regenerating a song's video
    /// produces the same pattern every time.
    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    // MARK: - Colour

    private nonisolated static func edgeColor(
        from image: CGImage,
        topPortion: Bool,
        context: CIContext
    ) -> UIColor {
        let input = CIImage(cgImage: image)
        let extent = input.extent
        let sampleHeight = max(1, extent.height * 0.16)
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
            return .black
        }

        var bitmap = [UInt8](repeating: 0, count: 4)
        bitmap.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            context.render(
                output,
                toBitmap: baseAddress,
                rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }
        return UIColor(
            red: CGFloat(bitmap[0]) / 255,
            green: CGFloat(bitmap[1]) / 255,
            blue: CGFloat(bitmap[2]) / 255,
            alpha: 1
        )
    }

    /// Cover edges are often muddy; nudging saturation and brightness keeps
    /// the moving washes from reading as grey smudges.
    private nonisolated static func vivid(_ color: UIColor) -> UIColor {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        ) else {
            return color
        }
        return UIColor(
            hue: hue,
            saturation: min(1, saturation * 1.35),
            brightness: min(1, max(brightness, 0.22) * 1.08),
            alpha: 1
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
