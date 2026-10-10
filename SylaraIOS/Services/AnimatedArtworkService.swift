import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

    static let rendererVersion = "v3"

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
        let url = await task.value
        generationTasks[key] = nil
        if let url {
            generatedURLs[key] = url
        }
        return url
    }

    private nonisolated static func generateVideo(
        from image: CGImage,
        destination: URL,
        size: CGSize
    ) async -> URL? {
        let frameRate: Int32 = 30
        let frameCount = 180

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
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 1_000_000)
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
        let topFadeHeight = topHeight > 0
            ? coverRect.height * 0.10
            : 0
        let bottomFadeHeight = bottomHeight > 0
            ? coverRect.height * 0.12
            : 0

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let background = makeBackgroundLayer(
            from: image,
            size: size,
            coverRect: coverRect,
            topHeight: topHeight,
            bottomHeight: bottomHeight,
            topFadeHeight: topFadeHeight,
            bottomFadeHeight: bottomFadeHeight,
            format: format
        )
        let coverLayer = makeCoverLayer(
            from: image,
            size: size,
            coverRect: coverRect,
            topFadeHeight: topFadeHeight,
            bottomFadeHeight: bottomFadeHeight
        )
        return makeFinalFrame(
            image: image,
            coverRect: coverRect,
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
        topFadeHeight: CGFloat,
        bottomFadeHeight: CGFloat,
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
            .applyingGaussianBlur(sigma: 42)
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

            let topStart = min(max(0, coverRect.minY), size.height)
            let topEnd = min(size.height, max(topStart + 1, topStart + topFadeHeight))
            let bottomStart = max(
                0,
                min(size.height - 1, coverRect.maxY - bottomFadeHeight)
            )
            let locations = [
                0,
                topStart / size.height,
                (topStart + topFadeHeight * 0.35) / size.height,
                (topStart + topFadeHeight * 0.72) / size.height,
                topEnd / size.height,
                bottomStart / size.height,
                (bottomStart + bottomFadeHeight * 0.28) / size.height,
                (bottomStart + bottomFadeHeight * 0.65) / size.height,
                1
            ]
            let colors = [
                UIColor.black.withAlphaComponent(0.52).cgColor,
                UIColor.black.withAlphaComponent(0.52).cgColor,
                UIColor.black.withAlphaComponent(0.38).cgColor,
                UIColor.black.withAlphaComponent(0.16).cgColor,
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.withAlphaComponent(0.16).cgColor,
                UIColor.black.withAlphaComponent(0.38).cgColor,
                UIColor.black.withAlphaComponent(0.56).cgColor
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
        topFadeHeight: CGFloat,
        bottomFadeHeight: CGFloat
    ) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIImage(cgImage: image).draw(in: coverRect)
            guard topFadeHeight > 0 || bottomFadeHeight > 0 else { return }

            context.cgContext.setBlendMode(.destinationIn)
            let topStart = min(max(0, coverRect.minY), size.height)
            let topEnd = min(size.height, topStart + topFadeHeight)
            let bottomEnd = min(size.height, max(topStart, coverRect.maxY))
            let bottomStart = max(topEnd, bottomEnd - bottomFadeHeight)
            let locations = [
                topStart / size.height,
                (topStart + topFadeHeight * 0.35) / size.height,
                (topStart + topFadeHeight * 0.72) / size.height,
                topEnd / size.height,
                bottomStart / size.height,
                (bottomStart + bottomFadeHeight * 0.28) / size.height,
                (bottomStart + bottomFadeHeight * 0.65) / size.height,
                bottomEnd / size.height
            ]
            let colors = [
                UIColor.white.withAlphaComponent(0).cgColor,
                UIColor.white.withAlphaComponent(0.18).cgColor,
                UIColor.white.withAlphaComponent(0.62).cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.white.withAlphaComponent(0.62).cgColor,
                UIColor.white.withAlphaComponent(0.18).cgColor,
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
        image: CGImage,
        coverRect: CGRect,
        background: UIImage?,
        coverLayer: UIImage?,
        size: CGSize,
        format: UIGraphicsImageRendererFormat
    ) -> CGImage? {
        UIGraphicsImageRenderer(size: size, format: format).image { _ in
            background?.draw(in: CGRect(origin: .zero, size: size))
            if let coverLayer {
                coverLayer.draw(in: CGRect(origin: .zero, size: size))
            } else {
                UIImage(cgImage: image).draw(in: coverRect)
            }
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
