import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    static let rendererVersion = "v8"

    var videoSize: CGSize {
        switch self {
        case .square:
            return CGSize(width: 720, height: 720)
        case .tall:
            return CGSize(width: 720, height: 960)
        }
    }
}

/// Crosses into a detached render task explicitly. `CGImage`/`UIImage` are not
/// declared `Sendable`, so the box makes the hand-off intentional rather than
/// relying on Swift 5's permissive concurrency checking.
private struct ImmersiveFrameInput: @unchecked Sendable {
    let image: CGImage
    let size: CGSize
}

private struct ImmersiveFrameOutput: @unchecked Sendable {
    let image: UIImage
}

actor AnimatedArtworkService {
    static let shared = AnimatedArtworkService()

    private var generatedURLs: [String: URL] = [:]
    private var generationTasks: [String: Task<URL?, Never>] = [:]
    /// Player-only still frames. Separate from `generatedURLs`: the lock screen
    /// caches mp4 files, the player needs one full-resolution UIImage per song.
    private var immersiveFrames: [String: ImmersiveFrameOutput] = [:]

    nonisolated static func previewImage(
        from image: CGImage,
        aspect: AnimatedArtworkAspect
    ) -> UIImage? {
        guard let frame = makeStaticFrame(from: image, size: aspect.videoSize) else {
            return nil
        }
        return UIImage(cgImage: frame)
    }

    /// The same renderer as the lock screen, at the app's screen dimensions.
    ///
    /// `makeStaticFrame` is deliberately size-agnostic; the lock screen asks for
    /// 720×720 or 720×960, the player asks for its own point size × scale. The
    /// cover is still aspect-filled to the full width and centred, so the two
    /// look identical apart from how much blurred edge is visible.
    /// Rendering runs off the main actor and is cached by the same identity the
    /// lock screen uses: song + cover key + renderer version.
    func immersiveFrame(
        songID: UUID,
        artworkKey: String,
        image: CGImage,
        size: CGSize
    ) async -> UIImage? {
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        let key = "\(songID.uuidString)-\(width)x\(height)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion)"
        if let cached = immersiveFrames[key] { return cached.image }

        let input = ImmersiveFrameInput(image: image, size: size)
        let output = await Task.detached(priority: .utility) { () -> ImmersiveFrameOutput? in
            guard let frame = Self.makeStaticFrame(from: input.image, size: input.size) else {
                return nil
            }
            return ImmersiveFrameOutput(image: UIImage(cgImage: frame))
        }.value
        guard let output else { return nil }

        // Bounded: a long listening session must not pin one full-screen bitmap
        // per song forever. Clearing all is fine — a flung-away frame simply
        // renders again when that song comes back.
        if immersiveFrames.count >= 4 {
            immersiveFrames.removeAll()
        }
        immersiveFrames[key] = output
        return output.image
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
        immersiveFrames.removeAll()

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
            ? coverRect.height * 0.15
            : 0
        let bottomMaskHeight = bottomHeight > 0
            ? coverRect.height * 0.17
            : 0
        let topMaskColor = darkened(
            edgeColor(from: image, topPortion: true),
            factor: 0.34
        )
        let bottomMaskColor = darkened(
            edgeColor(from: image, topPortion: false),
            factor: 0.26
        )

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let background = makeBackgroundLayer(
            from: image,
            size: size,
            coverRect: coverRect,
            topHeight: topHeight,
            bottomHeight: bottomHeight,
            topMaskHeight: topMaskHeight,
            bottomMaskHeight: bottomMaskHeight,
            topMaskColor: topMaskColor,
            bottomMaskColor: bottomMaskColor,
            format: format
        )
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

    private nonisolated static func makeBackgroundLayer(
        from image: CGImage,
        size: CGSize,
        coverRect: CGRect,
        topHeight: CGFloat,
        bottomHeight: CGFloat,
        topMaskHeight: CGFloat,
        bottomMaskHeight: CGFloat,
        topMaskColor: UIColor,
        bottomMaskColor: UIColor,
        format: UIGraphicsImageRendererFormat
    ) -> UIImage? {
        guard topHeight > 0 || bottomHeight > 0 else { return nil }

        let stripHeight = max(
            1,
            min(image.height / 5, Int(Double(image.height) * 0.12))
        )
        let topStrip = image.cropping(
            to: CGRect(x: 0, y: 0, width: image.width, height: stripHeight)
        )
        let bottomStrip = image.cropping(
            to: CGRect(
                x: 0,
                y: max(0, image.height - stripHeight),
                width: image.width,
                height: stripHeight
            )
        )
        let splitY = (size.height / 2).rounded(.down)
        let stripBackground = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if topHeight > 0, let topStrip {
                UIImage(cgImage: topStrip).draw(
                    in: CGRect(x: 0, y: 0, width: size.width, height: splitY)
                )
            }
            if bottomHeight > 0, let bottomStrip {
                UIImage(cgImage: bottomStrip).draw(
                    in: CGRect(
                        x: 0,
                        y: splitY,
                        width: size.width,
                        height: size.height - splitY
                    )
                )
            }
        }
        guard let stripCGImage = stripBackground.cgImage else { return nil }

        let ciContext = CIContext(options: nil)
        let input = CIImage(cgImage: stripCGImage)
        let blurred = input
            .clampedToExtent()
            // A deep blur keeps the stretched strips from reading as a picture.
            .applyingGaussianBlur(sigma: 68)
            .cropped(to: input.extent)
        let outputColorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let blurredBackground: UIImage
        if let blurredCGImage = ciContext.createCGImage(
            blurred,
            from: input.extent,
            format: .RGBA8,
            colorSpace: outputColorSpace
        ) {
            blurredBackground = UIImage(cgImage: blurredCGImage)
        } else {
            blurredBackground = stripBackground
        }

        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            blurredBackground.draw(in: CGRect(origin: .zero, size: size))
            let topEnd = min(size.height, coverRect.minY + topMaskHeight)
            let bottomStart = max(0, coverRect.maxY - bottomMaskHeight)
            let locations = [
                0,
                topEnd / size.height,
                bottomStart / size.height,
                1
            ]
            let colors = [
                topMaskColor.withAlphaComponent(0.82).cgColor,
                topMaskColor.withAlphaComponent(0).cgColor,
                bottomMaskColor.withAlphaComponent(0).cgColor,
                bottomMaskColor.withAlphaComponent(0.90).cgColor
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

    private nonisolated static func edgeColor(
        from image: CGImage,
        topPortion: Bool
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
            CIContext(options: nil).render(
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

    private nonisolated static func darkened(
        _ color: UIColor,
        factor: CGFloat
    ) -> UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .black
        }
        return UIColor(
            red: red * factor,
            green: green * factor,
            blue: blue * factor,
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
