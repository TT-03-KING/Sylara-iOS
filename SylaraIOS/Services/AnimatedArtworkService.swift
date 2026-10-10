import AVFoundation
import CoreImage
import CoreGraphics
import Foundation
import UIKit

enum AnimatedArtworkAspect: String {
    case square = "1x1"
    case tall = "3x4"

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
        let key = "\(songID.uuidString)-\(aspect.rawValue)-\(artworkKey)"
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
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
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
            guard let pool = adaptor.pixelBufferPool else { return nil }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else {
                return nil
            }
            drawFrame(
                frameImage,
                into: pixelBuffer,
                size: size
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
        size: CGSize
    ) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let colorSpace = image.colorSpace.flatMap {
            $0.model == .rgb ? $0 : nil
        } ?? CGColorSpaceCreateDeviceRGB()
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else {
            return
        }

        context.saveGState()
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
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

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        var extendedBackground: UIImage?
        if topHeight > 0 || bottomHeight > 0 {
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
            let backgroundImage = UIGraphicsImageRenderer(size: size, format: format).image { _ in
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
            guard let background = backgroundImage.cgImage else {
                return nil
            }

            let ciContext = CIContext(options: nil)
            let input = CIImage(cgImage: background)
            let blurred = input
                .clampedToExtent()
                .applyingGaussianBlur(sigma: 42)
                .cropped(to: input.extent)
            let outputColorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            guard let blurredCGImage = ciContext.createCGImage(
                blurred,
                from: input.extent,
                format: .RGBA8,
                colorSpace: outputColorSpace
            ) else {
                extendedBackground = UIImage(cgImage: background)
                return makeFinalFrame(
                    image: image,
                    coverRect: coverRect,
                    background: extendedBackground,
                    size: size,
                    format: format
                )
            }
            extendedBackground = UIImage(cgImage: blurredCGImage)
        }
        return makeFinalFrame(
            image: image,
            coverRect: coverRect,
            background: extendedBackground,
            size: size,
            format: format
        )
    }

    private nonisolated static func makeFinalFrame(
        image: CGImage,
        coverRect: CGRect,
        background: UIImage?,
        size: CGSize,
        format: UIGraphicsImageRendererFormat
    ) -> CGImage? {
        UIGraphicsImageRenderer(size: size, format: format).image { _ in
            background?.draw(in: CGRect(origin: .zero, size: size))
            UIImage(cgImage: image).draw(in: coverRect)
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
