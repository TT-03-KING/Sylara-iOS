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
    static let rendererVersion = "v12"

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

/// Renders the iOS 26 lock-screen full-screen artwork.
///
/// The effect is deliberately still: one composed frame is repeated as a short
/// clip, so the cover fills the lock screen without any motion. Only the way the
/// cover dissolves into the blurred surround is styled. The preview uses the
/// same frame, so nothing shifts when the video takes over.
actor AnimatedArtworkService {
    static let shared = AnimatedArtworkService()

    private var generatedURLs: [String: URL] = [:]
    private var generationTasks: [String: Task<URL?, Never>] = [:]
    private var didPruneStaleFiles = false

    nonisolated static func previewImage(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> UIImage? {
        guard let composition = makeComposition(from: image, aspect: aspect),
              let frame = renderFrame(composition: composition) else {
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

            // A still composition, repeated as a short clip. The system loops
            // the clip, so the cover stays full-screen and motionless.
            guard let composition = makeComposition(from: image, aspect: aspect) else {
                return nil
            }
            let frameRate: Int32 = 15
            let frameCount = 45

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
                    AVVideoAverageBitRateKey: 2_400_000,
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

            guard let frameImage = renderFrame(composition: composition) else {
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
        let glowTop: UIColor
        let glowBottom: UIColor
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
        let topMaskHeight = coverRect.minY > 0 ? coverRect.height * 0.16 : 0
        let bottomMaskHeight = coverRect.maxY < size.height ? coverRect.height * 0.18 : 0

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
        return Composition(
            size: size,
            background: background,
            cover: cover,
            glowTop: vivid(topColor),
            glowBottom: vivid(bottomColor),
            tall: aspect.isTall
        )
    }

    private nonisolated static func renderFrame(
        composition: Composition
    ) -> CGImage? {
        let size = composition.size
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true

        return UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let context = rendererContext.cgContext
            context.setFillColor(UIColor.black.cgColor)
            context.fill(CGRect(origin: .zero, size: size))

            // A still composition: the blurred copy is drawn a little
            // oversized so no edge can show, and the cover is untransformed.
            if let background = composition.background {
                let zoom: CGFloat = 1.11
                let width = size.width * zoom
                let height = size.height * zoom
                background.draw(in: CGRect(
                    x: (size.width - width) / 2,
                    y: (size.height - height) / 2,
                    width: width,
                    height: height
                ))
            }

            // Two cover-derived washes, fixed in place, so the blurred area
            // is never a flat slab of colour.
            drawGlow(
                in: context,
                color: composition.glowTop,
                center: CGPoint(x: size.width * 0.50, y: size.height * 0.28),
                radius: size.width * 0.62,
                alpha: 0.14
            )
            drawGlow(
                in: context,
                color: composition.glowBottom,
                center: CGPoint(x: size.width * 0.50, y: size.height * 0.74),
                radius: size.width * 0.55,
                alpha: 0.11
            )

            composition.cover.draw(in: CGRect(origin: .zero, size: size))

            drawVignette(in: context, size: size)
            drawScrims(in: context, size: size, tall: composition.tall)
        }.cgImage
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
        let topHeight = size.height * (tall ? 0.30 : 0.20)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.black.withAlphaComponent(tall ? 0.42 : 0.30).cgColor,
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

        let bottomHeight = size.height * (tall ? 0.42 : 0.30)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.withAlphaComponent(tall ? 0.55 : 0.42).cgColor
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
