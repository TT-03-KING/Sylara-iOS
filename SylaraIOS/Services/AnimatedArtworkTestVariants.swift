import CoreImage
import CoreGraphics
import UIKit

/// 锁屏 3:4 动画封面合成实验（临时文件，实验结束后整体移除）。
///
/// 目的：真机测定系统如何摆放 3:4 动画封面、屏幕 letterbox 区是否由系统
/// 自动取视频边缘色延伸填充。三个档位给出可区分的信号：
///
/// - A：封面 scale-to-fill **整个 3:4 画布**，零自绘氛围。若系统延伸视频
///   边缘，letterbox 应呈现封面的延续色，全屏看起来是一张图；若不延伸，
///   上下出现黑边。
/// - B：封面居中 720×720，上下留白画**洋红标记色**（RGB 1.0/0.0/0.78，
///   封面里不可能出现的颜色）。letterbox 若变洋红 → 系统在取视频边缘
///   延伸，且能直接读出延伸带的高度与渐变形态；若 letterbox 是黑/灰 →
///   系统不做延伸；若 letterbox 呈封面氛围色 → 系统改用静态 artwork 取色。
/// - C：封面居中 + 上下用“scale-to-fill 高斯模糊”氛围带 + 16% smoothstep
///   羽化融合（当前最优自绘的设备端实现），作为对照组。
///
/// 预览图与视频首帧共用同一套合成，保证静态全屏与动态显示一致。
enum AnimatedArtworkTestVariants {
    static let off = "off"
    static let validVariants = ["off", "A", "B", "C"]

    /// 洋红标记色：刻意选封面不可能出现的颜色。
    private static let markerColor = UIColor(red: 1.0, green: 0.0, blue: 0.78, alpha: 1)

    private nonisolated static let context = CIContext(options: [.useSoftwareRenderer: false])
    private nonisolated static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// 档位是否处于实验状态。
    nonisolated static func isActive(_ variant: String) -> Bool {
        variant == "A" || variant == "B" || variant == "C"
    }

    /// 档位对应的 3:4 / 1:1 资源首帧。preview 与视频共用，保证首帧一致。
    nonisolated static func previewImage(for variant: String, aspect: AnimatedArtworkAspect) -> UIImage? {
        guard isActive(variant) else { return nil }
        let size = aspect.videoSize
        switch variant {
        case "A":
            return variantA(cover: nil, size: size)
        case "B":
            return variantB(cover: nil, size: size)
        case "C":
            return variantC(cover: nil, size: size)
        default:
            return nil
        }
    }

    /// 带封面的入口（正常播放路径使用）。
    nonisolated static func previewImage(for variant: String, cover: CGImage, aspect: AnimatedArtworkAspect) -> UIImage? {
        guard isActive(variant) else { return nil }
        let size = aspect.videoSize
        switch variant {
        case "A": return variantA(cover: cover, size: size)
        case "B": return variantB(cover: cover, size: size)
        case "C": return variantC(cover: cover, size: size)
        default: return nil
        }
    }

    // MARK: - 几何

    /// 居中 1:1 封面在画布中的矩形。
    private nonisolated static func coverRect(for size: CGSize) -> CGRect {
        let side = min(size.width, size.height)
        return CGRect(
            x: (size.width - side) / 2,
            y: (size.height - side) / 2,
            width: side,
            height: side
        )
    }

    /// 封面 scale-to-fill 整个画布（裁切多余部分），零自绘。
    private nonisolated static func filled(_ cover: CGImage, _ size: CGSize) -> UIImage {
        let scale = max(size.width / CGFloat(cover.width), size.height / CGFloat(cover.height))
        let drawRect = CGRect(
            x: (size.width - CGFloat(cover.width) * scale) / 2,
            y: (size.height - CGFloat(cover.height) * scale) / 2,
            width: CGFloat(cover.width) * scale,
            height: CGFloat(cover.height) * scale
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: cover).draw(in: drawRect)
        }
    }

    // MARK: - 档位 A

    private nonisolated static func variantA(cover: CGImage?, size: CGSize) -> UIImage {
        // cover 为 nil 仅发生在无封面可用的极端情况：退化为纯洋红便于识别。
        guard let cover else { return solidMarker(size: size) }
        return filled(cover, size)
    }

    // MARK: - 档位 B

    private nonisolated static func variantB(cover: CGImage?, size: CGSize) -> UIImage {
        let rect = coverRect(for: size)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            markerColor.setFill()
            context.cgContext.fill(CGRect(origin: .zero, size: size))
            if let cover {
                UIImage(cgImage: cover).draw(in: rect)
            }
        }
    }

    // MARK: - 档位 C

    private nonisolated static func variantC(cover: CGImage?, size: CGSize) -> UIImage {
        guard let cover else { return solidMarker(size: size) }
        let rect = coverRect(for: size)
        let canvas = CGRect(origin: .zero, size: size)

        // 玻璃层：封面 scale-to-fill 后高斯模糊。clampedToExtent 让模糊采样
        // 向外延伸，避免画布边缘发虚出现暗边。
        let glass = CIImage(image: filled(cover, size))?
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 22])
            .cropped(to: canvas)
        guard let glassCI = glass else { return filled(cover, size) }

        // 前景：封面 1:1 居中（CI 坐标系原点在左下，需要翻转 y）。
        let foreground = CIImage(cgImage: cover)
            .transformed(by: CGAffineTransform(
                translationX: rect.minX,
                y: size.height - rect.maxY
            ))

        // 融合蒙版：白 = 前景，黑 = 玻璃。上下各 16% 封面高度的 smoothstep
        // 过渡（连续曲线，无停靠点折角）。
        guard let mask = featherMask(size: size, coverRect: rect, fraction: 0.16) else {
            return filled(cover, size)
        }
        let composed = foreground
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: glassCI,
                kCIInputMaskImageKey: mask
            ])
            .cropped(to: canvas)
        guard let cg = context.createCGImage(composed, from: canvas, format: .RGBA8, colorSpace: colorSpace) else {
            return filled(cover, size)
        }
        return UIImage(cgImage: cg)
    }

    /// smoothstep 渐变蒙版（UIKit 坐标绘制后翻转为 CI 坐标）。
    private nonisolated static func featherMask(
        size: CGSize,
        coverRect: CGRect,
        fraction: CGFloat
    ) -> CIImage? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let cgContext = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        cgContext.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 翻成左上角原点，与 UIKit 绘制习惯一致。
        cgContext.translateBy(x: 0, y: CGFloat(height))
        cgContext.scaleBy(x: 1, y: -1)

        let band = max(1, coverRect.height * fraction)
        let topStart = coverRect.minY
        let bottomEnd = coverRect.maxY
        // 逐行填充，alpha = smoothstep(进入封面带的进度)。
        cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        for y in Int(topStart.rounded(.down))...min(height - 1, Int(bottomEnd.rounded(.up))) {
            let yy = CGFloat(y)
            var alpha: CGFloat = 1
            if yy < topStart + band {
                alpha = smoothstep((yy - topStart) / band)
            } else if yy > bottomEnd - band {
                alpha = smoothstep((bottomEnd - yy) / band)
            }
            cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
            cgContext.fill(CGRect(x: 0, y: yy, width: CGFloat(width), height: 1))
        }
        return CIImage(cgImage: cgContext.makeImage()!)
    }

    private nonisolated static func smoothstep(_ x: CGFloat) -> CGFloat {
        let t = max(0, min(1, x))
        return t * t * (3 - 2 * t)
    }

    private nonisolated static func solidMarker(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            markerColor.setFill()
            context.cgContext.fill(CGRect(origin: .zero, size: size))
        }
    }
}
