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
        image: CGImage,
        aspect: AnimatedArtworkAspect
    ) async -> URL? {
        let key = "\(songID.uuidString)-\(aspect.rawValue)"
        if let cached = generatedURLs[key],
           FileManager.default.fileExists(atPath: cached.path) {
            return cached
        }

        let destination = AppDirectories.animatedArtworkDirectory
            .appendingPathComponent("\(key).mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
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
            let colorContext = CIContext(options: nil)
            let topColor = averageColor(
                from: image,
                topPortion: true,
                context: colorContext
            )
            let bottomColor = averageColor(
                from: image,
                topPortion: false,
                context: colorContext
            )

            for frame in 0..<frameCount {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                guard let pool = adaptor.pixelBufferPool else { return nil }
                var pixelBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
                      let pixelBuffer else {
                    return nil
                }
                drawFrame(
                    image,
                    into: pixelBuffer,
                    size: size,
                    progress: Double(frame) / Double(max(frameCount - 1, 1)),
                    topColor: topColor,
                    bottomColor: bottomColor
                )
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
        progress: Double,
        topColor: CGColor,
        bottomColor: CGColor
    ) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let context = CGContext(
                data: baseAddress,
                width: Int(size.width),
                height: Int(size.height),
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else {
            return
        }

        context.setFillColor(topColor)
        context.fill(
            CGRect(x: 0, y: 0, width: size.width, height: size.height / 2)
        )
        context.setFillColor(bottomColor)
        context.fill(
            CGRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2)
        )

        let imageAspect = CGFloat(image.width) / max(CGFloat(image.height), 1)
        let coverWidth = size.width
        var coverHeight = coverWidth / max(imageAspect, 0.01)
        if coverHeight > size.height {
            coverHeight = size.height
        }
        let wave = (sin(progress * .pi * 2 - .pi / 2) + 1) / 2
        let zoom = 1.005 + wave * 0.018
        let drawWidth = coverWidth * zoom
        let drawHeight = coverHeight * zoom
        let coverRect = CGRect(
            x: (size.width - drawWidth) / 2,
            y: (size.height - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        )
        context.saveGState()
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.clip(to: coverRect)
        context.draw(image, in: coverRect)
        context.restoreGState()
    }

    private nonisolated static func averageColor(
        from image: CGImage,
        topPortion: Bool,
        context: CIContext
    ) -> CGColor {
        let input = CIImage(cgImage: image)
        let extent = input.extent
        let sampleHeight = max(1, extent.height * 0.38)
        let sampleY = topPortion
            ? extent.maxY - sampleHeight
            : extent.minY
        let sample = CGRect(
            x: extent.minX,
            y: sampleY,
            width: extent.width,
            height: sampleHeight
        )
        guard let filter = CIFilter(
            name: "CIAreaAverage",
            parameters: [
                kCIInputImageKey: input,
                kCIInputExtentKey: CIVector(cgRect: sample)
            ]
        ),
        let output = filter.outputImage else {
            return UIColor.black.cgColor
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
        return CGColor(
            red: CGFloat(bitmap[0]) / 255,
            green: CGFloat(bitmap[1]) / 255,
            blue: CGFloat(bitmap[2]) / 255,
            alpha: 1
        )
    }
}
