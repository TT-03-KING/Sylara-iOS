import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import UIKit

/// 一首歌用于匹配动态封面的信息快照。
///
/// `Song` 是 SwiftData 模型，不跨 actor 传递；这里在进入异步前把需要的字段
/// 抄成值类型。
struct MotionCoverQuery: Hashable, Sendable {
    let songID: UUID
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
}

/// Apple Music 网页动态封面：解析公开页面的 `serialized-server-data`，按专辑
/// 匹配到对应的 HLS 动态封面并下载到本地缓存。
///
/// 不是官方 API：页面结构变化时只表现为“没有动态封面”，静态封面照常显示。
/// 默认关闭，只有用户在设置里打开才发请求。
actor MotionCoverStore {
    static let shared = MotionCoverStore()

    private let session: URLSession
    private let directory: URL
    private static let maximumBytes = 16 * 1024 * 1024
    private var misses: Set<UUID> = []
    private var inFlight: [UUID: Task<URL?, Never>] = [:]
    private var remoteInFlight: [UUID: Task<URL?, Never>] = [:]

    private init() {
        // 默认配置带 URLCache：同一专辑页/搜索结果重复命中时省掉整页下载
        // （网易云兜底失败后重试、连续几首同专辑的歌都会重复访问同一个页面）。
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 90
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        session = URLSession(configuration: configuration)
        directory = Self.storageDirectory()
        // 1:1 兜底动态封面已弃用：清掉历史上按网易云兜底下载的 720p 视频与
        // 旧版预览图，避免旧文件继续被当作动态封面，也回收磁盘。
        Task.detached(priority: .utility) {
            Self.purgeLegacySquareCovers()
        }
    }

    /// 删除带 `.intra` 标记（网易云兜底转码）的歌所对应的全部缓存文件。
    /// Apple Music 下载的 3:4 视频没有该标记，不受影响。
    private nonisolated static func purgeLegacySquareCovers() {
        let directory = storageDirectory()
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in contents where file.hasSuffix(".intra") {
            let songPrefix = String(file.dropLast(".intra".count))
            for candidate in contents where candidate.hasPrefix(songPrefix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(candidate))
            }
        }
    }

    /// 动态封面缓存目录。v2 起对第三方兜底封面做“全关键帧”转码，旧目录里
    /// 的原始长 GOP 文件直接作废，避免继续命中导致闪烁。
    private nonisolated static func storageDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("MotionCovers", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
    }

    /// 该歌的动态封面是否是已经转码过的第三方（网易云）兜底视频。
    nonisolated static func isNormalizedRemoteCover(songID: UUID?) -> Bool {
        guard let songID else { return false }
        let marker = storageDirectory().appendingPathComponent("\(songID.uuidString).intra")
        return FileManager.default.fileExists(atPath: marker.path)
    }

    /// 第三方兜底动态封面的“首帧预览图”（1:1 / 3:4）。
    ///
    /// 系统会先显示 `MPMediaItemAnimatedArtwork` 的 preview image，再切到
    /// 视频；preview 必须和视频第一帧一致，否则每次切锁屏/解锁都会看到一次
    /// “静态海报 → 动态首帧”的跳变。Apple Music 路径仍用静态封面生成预览，
    /// 这里只服务网易云兜底。
    nonisolated static func previewFileURL(
        for songID: UUID,
        aspect: AnimatedArtworkAspect
    ) -> URL {
        storageDirectory().appendingPathComponent(
            "\(songID.uuidString)-\(aspect.rawValue)-\(AnimatedArtworkAspect.rendererVersion).png"
        )
    }

    nonisolated static func cachedPreviewImage(
        for songID: UUID?,
        aspect: AnimatedArtworkAspect
    ) -> UIImage? {
        guard let songID else { return nil }
        let url = previewFileURL(for: songID, aspect: aspect)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// 只查本地已缓存的动态封面；锁屏动画封面用它，不发网络请求。
    func cachedAssetURL(for songID: UUID) async -> URL? {
        let destination = directory.appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
    }

    /// 动态封面解析的统一入口，播放页与播放预热共用，保证策略只有一份。
    ///
    /// 动态封面只有两种模式：**3:4 视频** 与 **静态全屏（2048 封面）**。
    /// 3:4 来源两个都试：**Apple Music 优先**，miss 才网易云直连；
    /// 网易云返回的素材也要过 3:4 校验（`cacheRemoteCover`），1:1 一律
    /// 弃用——两边都拿不到就返回 nil，调用方落到静态全屏。
    func resolve(
        for query: MotionCoverQuery,
        neteaseLookup: @escaping @MainActor () async throws -> URL?
    ) async -> URL? {
        if let fromApple = await asset(for: query) {
            return fromApple
        }
        if let remote = try? await neteaseLookup() {
            return await cacheRemoteCover(for: query.songID, from: remote)
        }
        return nil
    }

    func asset(for query: MotionCoverQuery) async -> URL? {
        let destination = directory.appendingPathComponent("\(query.songID.uuidString).mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        if misses.contains(query.songID) { return nil }
        if let running = inFlight[query.songID] { return await running.value }

        let task = Task<URL?, Never> { [session, directory] in
            do {
                guard let video = try await MotionCoverStore.findVideo(for: query, session: session) else {
                    return nil
                }
                let data = try await MotionCoverStore.download(video, session: session)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                // Apple 匹配结果同样过 3:4 校验（squareVideo 已不取，双保险）。
                guard await Self.isTallVideo(destination) else {
                    try? FileManager.default.removeItem(at: destination)
                    AppLog.log("Motion cover apple rejected (not 3:4): \(query.title)")
                    return nil
                }
                return destination
            } catch {
                return nil
            }
        }
        inFlight[query.songID] = task
        let result = await task.value
        inFlight[query.songID] = nil
        if result == nil {
            misses.insert(query.songID)
            AppLog.log("Motion cover miss: \(query.title) / \(query.artist)")
        } else {
            AppLog.log("Motion cover cached: \(query.title) / \(query.artist) -> \(result?.lastPathComponent ?? "")")
        }
        return result
    }

    /// 把网易云动态封面 mp4 下载到与 Apple Music 相同的缓存槽。
    ///
    /// 只在 Apple Music 没有 3:4 motion video 时调用；素材过 3:4 校验后才
    /// 保留（1:1 直接放弃，调用方落到静态全屏）。下次同一首歌直接命中本地文件。
    func cacheRemoteCover(for songID: UUID, from rawURL: URL) async -> URL? {
        let destination = directory.appendingPathComponent("\(songID.uuidString).mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        // 网易云返回 http 直链；ATS 会直接拒绝，这里升级到 https。
        guard let remoteURL = rawURL.upgradedToHTTPS else {
            AppLog.log("Motion cover remote download rejected scheme: \(rawURL.scheme ?? "")")
            return nil
        }
        // 播放页和锁屏预取可能同时触发；只发一次下载。
        if let running = remoteInFlight[songID] {
            return await running.value
        }
        let task = Task<URL?, Never> { [session, directory] in
            do {
                let (data, response) = try await session.data(from: remoteURL)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      !data.isEmpty,
                      data.count <= MotionCoverStore.maximumBytes else {
                    AppLog.log("Motion cover remote download rejected: \(remoteURL.absoluteString)")
                    return nil
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let raw = directory.appendingPathComponent("\(songID.uuidString).download.mp4")
                try data.write(to: raw, options: .atomic)
                // 动态封面只收 3:4：网易云返回 1:1（多数如此）时直接放弃，
                // 落到静态全屏；3:4 才保留，且不做 720 转码（与 Apple 素材
                // 同待遇，保持原分辨率与比例）。
                guard await Self.isTallVideo(raw) else {
                    try? FileManager.default.removeItem(at: raw)
                    AppLog.log("Motion cover remote rejected (not 3:4): \(songID.uuidString.prefix(8))")
                    return nil
                }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: raw, to: destination)
                AppLog.log("Motion cover remote cached tall: \(destination.lastPathComponent) bytes=\(data.count)")
                return destination
            } catch {
                AppLog.log("Motion cover remote download failed: \(error.localizedDescription)")
                return nil
            }
        }
        remoteInFlight[songID] = task
        let result = await task.value
        remoteInFlight[songID] = nil
        if result == nil { misses.insert(songID) }
        return result
    }

    /// 远程视频是否为 3:4（锁屏动态封面唯一接受的比例）。
    nonisolated static func isTallVideo(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              size.width > 0, size.height > 0 else {
            return false
        }
        return abs(size.width / size.height - 0.75) < 0.04
    }

    /// 同步查本地动态封面缓存。播放页切歌/切回封面时先用它，避免先显示静态帧。
    nonisolated static func cachedFileURL(for songID: UUID?) -> URL? {
        guard let songID else { return nil }
        let url = storageDirectory().appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 生成与第三方动态视频首帧一致的预览图（1:1 方形和 3:4 锁屏图）。
    ///
    /// 3:4 预览按照与 `renderTallMotion` 完全相同的几何/主题色/羽化曲线渲染
    /// 首帧，这样系统锁屏拿到的 preview 和 `tallmotion-*.mp4` 第一帧一致。
    nonisolated static func ensurePreviews(for songID: UUID, cover: CGImage) async {
        guard isNormalizedRemoteCover(songID: songID) else { return }
        let directory = storageDirectory()
        let source = directory.appendingPathComponent("\(songID.uuidString).mp4")
        let squarePreview = previewFileURL(for: songID, aspect: .square)
        let tallPreview = previewFileURL(for: songID, aspect: .tall)
        let needsSquare = !FileManager.default.fileExists(atPath: squarePreview.path)
        let needsTall = !FileManager.default.fileExists(atPath: tallPreview.path)
        guard (needsSquare || needsTall),
              let frame = await firstFrame(of: source) else { return }
        if needsSquare {
            let size = AnimatedArtworkAspect.square.videoSize
            if let image = squarePreviewImage(from: frame, size: size),
               let data = image.pngData() {
                try? data.write(to: squarePreview, options: .atomic)
            }
        }
        if needsTall {
            if let image = tallPreviewImage(from: frame),
               let data = image.pngData() {
                try? data.write(to: tallPreview, options: .atomic)
            }
        }
        AppLog.log("Motion cover previews generated: \(songID.uuidString.prefix(8))")
    }

    private nonisolated static func firstFrame(of url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            let result = try await generator.image(at: .zero)
            return result.image
        } catch {
            return nil
        }
    }

    private nonisolated static func squarePreviewImage(from frame: CGImage, size: CGSize) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: frame).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// 与 `renderTallMotion` 首帧一致（P3 布局）：1:1 帧放大 1.10 裁左右各 5%、
    /// 顶部贴齐，底部 300px 镜像倒影 + 连续梯度模糊（0→40）。preview 必须等于
    /// 视频第一帧，否则锁屏下拉/上拉会看到“静态→视频首帧”的跳变。
    private nonisolated static func tallPreviewImage(
        from frame: CGImage
    ) -> UIImage? {
        AnimatedArtworkService.tallStaticFrame(from: frame).map { UIImage(cgImage: $0) }
    }

    // MARK: - 第三方封面：全关键帧转码

    /// 第三方（网易云）动态封面统一的编码设置：**每帧都是关键帧**。
    ///
    /// 实测网易云原始 mp4 是 720×720 / 24fps / 96 帧只有一个关键帧的长 GOP，
    /// 还带 edit list。任何循环回到起点、解码器被 flush（切前后台、锁屏上拉
    /// 下拉）之后，播放器都要回到第 0 个关键帧重新解码，中间会出现没有画面
    /// 的一瞬 —— App 内 `AVPlayerLayer` 和系统锁屏渲染端都会表现为“闪一下”。
    /// 把兜底视频重编码为 all-intra 后，任意时间点都能立即出帧，从根上消除
    /// 恢复时的空白帧。
    private nonisolated static func presentationWriterSettings(for size: CGSize) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 1
            ]
        ]
    }

    /// 把下载到的第三方动态封面转成 720×720、all-intra、时间戳从 0 开始的 mp4。
    private nonisolated static func transcodeForPresentation(
        source: URL,
        destination: URL,
        songID: UUID
    ) async -> Bool {
        let renderSize = CGSize(width: 720, height: 720)
        do {
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                return false
            }
            let natural = try await track.load(.naturalSize)
            let preferred = try await track.load(.preferredTransform)
            let duration = try await asset.load(.duration)
            guard duration.seconds.isFinite, duration.seconds > 0 else { return false }

            let composition = readerComposition(
                track: track,
                natural: natural,
                preferred: preferred,
                duration: duration,
                renderSize: renderSize,
                frameDuration: await readerFrameDuration(for: track)
            )
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderVideoCompositionOutput(
                videoTracks: [track],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            output.videoComposition = composition
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }

            let temporary = destination.appendingPathExtension("tmp.mp4")
            try? FileManager.default.removeItem(at: temporary)
            let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: presentationWriterSettings(for: renderSize)
            )
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: Int(renderSize.width),
                    kCVPixelBufferHeightKey as String: Int(renderSize.height)
                ]
            )
            guard writer.canAdd(input) else {
                reader.cancelReading()
                return false
            }
            writer.add(input)
            guard writer.startWriting() else {
                reader.cancelReading()
                return false
            }
            writer.startSession(atSourceTime: .zero)

            var firstPTS: CMTime?
            var lastPTS: CMTime?
            var wrote = false
            var failed = false
            while !failed, reader.status == .reading {
                guard let sample = output.copyNextSampleBuffer() else { break }
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let base = firstPTS ?? pts
                if firstPTS == nil { firstPTS = base }
                let outputPTS = CMTimeSubtract(pts, base)
                if let lastPTS, CMTimeCompare(outputPTS, lastPTS) <= 0 { continue }

                var spins = 0
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing || Task.isCancelled {
                        failed = true
                        break
                    }
                    spins += 1
                    guard spins < 2_000 else {
                        failed = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                if failed { break }
                guard adaptor.append(frame, withPresentationTime: outputPTS) else {
                    failed = true
                    break
                }
                lastPTS = outputPTS
                wrote = true
            }

            if failed || reader.status == .failed {
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: temporary)
                AppLog.log(
                    "Motion cover transcode read failed: "
                        + (reader.error?.localizedDescription ?? "status=\(reader.status.rawValue)")
                )
                return false
            }
            reader.cancelReading()
            guard wrote else {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: temporary)
                return false
            }
            input.markAsFinished()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting { continuation.resume() }
            }
            guard writer.status == .completed else {
                AppLog.log(
                    "Motion cover transcode write failed: "
                        + (writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)")
                )
                try? FileManager.default.removeItem(at: temporary)
                return false
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
            AppLog.log("Motion cover transcode completed: \(songID.uuidString.prefix(8))")
            return true
        } catch {
            AppLog.log("Motion cover transcode failed: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 3:4 动态封面合成

    /// 把 1:1 的动态封面合成为 3:4 锁屏视频（P3 布局）：
    /// 视频放大 1.10、水平裁掉左右各 64px，顶部贴齐占 1284×1412；
    /// 底部 300px = 视频首帧封面底部 300 行镜像倒影 + 连续梯度模糊 0→40，
    /// 与静态封面完全同几何。
    nonisolated func composeTallMotion(
        foreground: URL,
        destination: URL
    ) async -> Bool {
        await Self.renderTallMotion(
            foreground: foreground,
            destination: destination
        )
    }

    /// 跟随 `AnimatedArtworkAspect.tall.videoSize`：系统在真机上请求的
    /// 精确尺寸（1284×1712），合成低于该分辨率会在锁屏放大后发糊。
    private nonisolated static var tallRenderSize: CGSize {
        AnimatedArtworkAspect.tall.videoSize
    }

    private static func renderTallMotion(
        foreground: URL,
        destination: URL
    ) async -> Bool {
        let renderSize = tallRenderSize
        let canvasRect = CGRect(origin: .zero, size: renderSize)
        let midSide = (renderSize.width * AnimatedArtworkAspect.tallCoverScale).rounded()
        let midSize = CGSize(width: midSide, height: midSide)
        // P3：封面顶部贴齐，中间区从画布顶部开始占 0..1412，底部 300 留给
        // 镜像倒影补区。Core Image 原点在左下，所以中间区在 CI 坐标系里的
        // y 起点是 1712 - 1412 = 300。
        let midOrigin = CGPoint(
            x: (renderSize.width - midSide) / 2,
            y: renderSize.height - midSide
        )
        do {
            let fgAsset = AVURLAsset(url: foreground)
            guard let fgTrack = try await fgAsset.loadTracks(withMediaType: .video).first else {
                return false
            }
            let fgNatural = try await fgTrack.load(.naturalSize)
            let fgPreferred = try await fgTrack.load(.preferredTransform)
            let fgDuration = try await fgAsset.load(.duration)
            guard fgDuration.seconds.isFinite, fgDuration.seconds > 0 else { return false }

            // 补区来自视频首帧的 29 静态布局（与 tall 预览同源，首帧一致）。
            guard let first = await Self.firstFrame(of: foreground),
                  let backdrop = AnimatedArtworkService.tallStaticFrame(from: first) else {
                return false
            }
            let backdropCI = CIImage(cgImage: backdrop)
            let renderContext = CIContext(options: [.useSoftwareRenderer: false])
            let renderColorSpace = CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()

            // 中间区：1:1 视频放大到 1412×1412（scale-to-fill），合成时按
            // midOrigin（-64, 300）偏移（顶对齐），裁掉左右各 64px 得到 1284 宽。
            let fgComposition = Self.readerComposition(
                track: fgTrack,
                natural: fgNatural,
                preferred: fgPreferred,
                duration: fgDuration,
                renderSize: midSize,
                frameDuration: await Self.readerFrameDuration(for: fgTrack),
                fillsCanvas: true
            )

            // 前景逐帧经 reader 的 video composition 读出（已按 preferredTransform 摆正并缩放）。
            let fgReader = try AVAssetReader(asset: fgAsset)
            let fgOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [fgTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            fgOutput.videoComposition = fgComposition
            fgOutput.alwaysCopiesSampleData = false
            guard fgReader.canAdd(fgOutput) else { return false }
            fgReader.add(fgOutput)
            guard fgReader.startReading() else { return false }

            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: Self.presentationWriterSettings(for: renderSize)
            )
            input.expectsMediaDataInRealTime = false
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: Int(renderSize.width),
                    kCVPixelBufferHeightKey as String: Int(renderSize.height)
                ]
            )
            guard writer.canAdd(input) else { return false }
            writer.add(input)
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: .zero)
            guard let pool = adaptor.pixelBufferPool else { return false }

            var firstPTS: CMTime?
            var lastPTS: CMTime?
            var wroteFrame = false
            var failed = false

            // 中间区相对画布的平移（Core Image 原点左下；底部补区高 300，
            // 与左上坐标系下的 y 一致）。
            let placeTransform = CGAffineTransform(
                translationX: midOrigin.x,
                y: midOrigin.y
            )

            while !failed, fgReader.status == .reading {
                guard let sample = fgOutput.copyNextSampleBuffer() else { break }
                guard let fgBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let base = firstPTS ?? pts
                if firstPTS == nil { firstPTS = base }
                let outputPTS = CMTimeSubtract(pts, base)
                if let lastPTS, CMTimeCompare(outputPTS, lastPTS) <= 0 { continue }

                var spins = 0
                while !input.isReadyForMoreMediaData {
                    if writer.status != .writing || Task.isCancelled {
                        failed = true
                        break
                    }
                    spins += 1
                    guard spins < 2_000 else {
                        failed = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
                if failed { break }

                var outBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuffer) == kCVReturnSuccess,
                      let outBuffer else {
                    failed = true
                    break
                }
                let frameCI = CIImage(cvPixelBuffer: fgBuffer)
                    .transformed(by: placeTransform)
                let composed = frameCI.composited(over: backdropCI).cropped(to: canvasRect)
                renderContext.render(
                    composed,
                    to: outBuffer,
                    bounds: canvasRect,
                    colorSpace: renderColorSpace
                )
                guard adaptor.append(outBuffer, withPresentationTime: outputPTS) else {
                    failed = true
                    break
                }
                lastPTS = outputPTS
                wroteFrame = true
            }

            if failed || fgReader.status == .failed {
                fgReader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
                AppLog.log(
                    "Motion cover tall compose read failed: "
                        + (fgReader.error?.localizedDescription ?? "status=\(fgReader.status.rawValue)")
                )
                return false
            }
            fgReader.cancelReading()
            guard wroteFrame else {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
                return false
            }
            input.markAsFinished()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting { continuation.resume() }
            }
            guard writer.status == .completed else {
                AppLog.log(
                    "Motion cover tall compose write failed: "
                        + (writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)")
                )
                try? FileManager.default.removeItem(at: destination)
                return false
            }
            AppLog.log("Motion cover tall composed: \(destination.lastPathComponent)")
            return true
        } catch {
            AppLog.log("Motion cover tall compose failed: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: destination)
            return false
        }
    }

    /// 按轨道实际帧率设置合成帧间隔：否则 24fps 的第三方素材会被按 30fps
    /// 重采样，平白多出重复帧、拉长转码时间。
    private nonisolated static func readerFrameDuration(for track: AVAssetTrack) async -> CMTime {
        let fps = (try? await track.load(.nominalFrameRate)) ?? 0
        guard fps > 1 else { return CMTime(value: 1, timescale: 30) }
        return CMTime(value: 1, timescale: Int32(fps.rounded()))
    }

    /// 给 `AVAssetReader` 用的一层直通 video composition：把轨道按
    /// preferredTransform 摆正并等比缩放到指定画布大小。
    private nonisolated static func readerComposition(
        track: AVAssetTrack,
        natural: CGSize,
        preferred: CGAffineTransform,
        duration: CMTime,
        renderSize: CGSize,
        frameDuration: CMTime,
        fillsCanvas: Bool = false
    ) -> AVMutableVideoComposition {
        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        composition.frameDuration = frameDuration
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let oriented = CGRect(origin: .zero, size: natural).applying(preferred)
        let width = abs(oriented.width)
        let height = abs(oriented.height)
        if width > 0, height > 0 {
            // fillsCanvas = scale-to-fill 铺满画布；否则 fit 居中。
            let scale = fillsCanvas
                ? max(renderSize.width / width, renderSize.height / height)
                : min(renderSize.width / width, renderSize.height / height)
            let transform = preferred
                .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(
                    translationX: (renderSize.width - width * scale) / 2,
                    y: (renderSize.height - height * scale) / 2
                ))
            layer.setTransform(transform, at: .zero)
        }
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }

    // MARK: - 匹配

    private struct AlbumHit: Sendable {
        let id: String
        let title: String
        let artists: [String]
    }

    private struct SongHit: Sendable {
        let albumID: String
        let title: String
        let artists: [String]
    }

    private struct AlbumPage {
        let id: String
        let title: String
        let artists: [String]
        let tracks: [(title: String, duration: TimeInterval)]
        let tallVideo: URL?
        let squareVideo: URL?
    }

    private static func findVideo(for query: MotionCoverQuery, session: URLSession) async throws -> URL? {
        guard !query.album.isEmpty,
              !query.artist.isEmpty else { return nil }
        // 两次搜索并行发出：专辑名搜索与歌名搜索互不依赖，原来串行等于把
        // 命中率最高的歌名搜索整体压在专辑搜索之后，白等一轮整页下载+解析。
        // 两条都用 async let 起飞，再按原优先级（专辑优先）消费结果。
        async let albumSearch = searchHTML(term: "\(query.album) \(query.artist)", session: session)
        async let songSearch = searchHTML(term: "\(query.title) \(query.artist)", session: session)

        let searchAlbum = try await albumSearch
        if let parsed = parseSearch(searchAlbum) {
            let albums = parsed.albums.filter {
                sameRelease($0.title, query.album) && creditsArtist($0.artists, query.artist)
            }
            let exact = albums.filter { normalized($0.title) == normalized(query.album) }
            if let video = try await openAlbums((exact.isEmpty ? albums : exact).map(\.id), query: query, session: session) {
                return video
            }
        }
        if let parsed = parseSearch(try await songSearch) {
            let songs = parsed.songs.filter {
                titleMatches($0.title, query.title) && creditsArtist($0.artists, query.artist)
            }
            var ids: [String] = []
            for song in songs where !ids.contains(song.albumID) {
                ids.append(song.albumID)
            }
            if let video = try await openAlbums(ids, query: query, session: session) {
                return video
            }
        }
        return nil
    }

    private static func openAlbums(_ ids: [String], query: MotionCoverQuery, session: URLSession) async throws -> URL? {
        // 每个专辑页都要整页下载 + 解析；候选最多 4 个，串行最坏要等 4 段往返。
        // 全部并发抓取（受 `prefix(4)` 限制），再按原候选顺序取第一个命中。
        let candidates = Array(ids.prefix(4))
        guard !candidates.isEmpty else { return nil }
        let hits = await withTaskGroup(of: (Int, URL?).self) { group -> [(Int, URL?)] in
            for (index, id) in candidates.enumerated() {
                group.addTask {
                    guard let html = try? await page("album/\(id)", session: session),
                          let album = parseAlbum(html) else {
                        return (index, nil)
                    }
                    guard sameRelease(album.title, query.album) || titleMatches(album.title, query.album) else {
                        return (index, nil)
                    }
                    let hasTrack = album.tracks.contains {
                        titleMatches($0.title, query.title) && abs($0.duration - query.duration) <= 6
                    }
                    guard hasTrack else { return (index, nil) }
                    // 动态封面只收 3:4（tall）素材：1:1 视频的水准不如 2048
                    // 静态全屏，策略已改为「3:4 视频 / 静态全屏」两种模式。
                    return (index, album.tallVideo)
                }
            }
            var collected: [(Int, URL?)] = []
            for await hit in group { collected.append(hit) }
            return collected
        }
        for (index, url) in hits.sorted(by: { $0.0 < $1.0 }) {
            guard let url else { continue }
            AppLog.log("Motion cover video found: album=\(candidates[index])")
            return url
        }
        return nil
    }

    // MARK: - 网页请求与解析

    private static func searchHTML(term: String, session: URLSession) async throws -> String {
        let encoded = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? term
        return try await page("search?term=\(encoded)", session: session)
    }

    private static func page(_ path: String, session: URLSession) async throws -> String {
        guard let url = URL(string: "https://music.apple.com/cn/\(path)") else { return "" }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseSearch(_ html: String) -> (albums: [AlbumHit], songs: [SongHit])? {
        guard let sections = sections(from: html) else { return nil }

        // Apple Music 把同一个搜索结果拆成多条重复 item：有的只有标题、有的
        // 只有艺人。这里按 id 聚合，不再要求单条同时有两者。
        var albumTitles: [String: String] = [:]
        var albumArtists: [String: [String]] = [:]
        var songTitles: [String: String] = [:]
        var songArtists: [String: [String]] = [:]
        var songAlbumIDs: [String: String] = [:]

        for item in sections.flatMap(items) {
            guard let descriptor = item["contentDescriptor"] as? [String: Any],
                  let kind = descriptor["kind"] as? String,
                  let id = descriptor["identifiers"].flatMap({ ($0 as? [String: Any])?["storeAdamID"] as? String }) else { continue }
            let title = (item["title"] as? String)
                ?? titles(item["titleLinks"]).first
                ?? ""
            let artists = titles(item["subtitleLinks"])

            switch kind {
            case "album":
                if !title.isEmpty { albumTitles[id] = title }
                if !artists.isEmpty {
                    var existing = albumArtists[id] ?? []
                    for artist in artists where !existing.contains(artist) {
                        existing.append(artist)
                    }
                    albumArtists[id] = existing
                }
            case "song":
                if !title.isEmpty { songTitles[id] = title }
                if !artists.isEmpty {
                    var existing = songArtists[id] ?? []
                    for artist in artists where !existing.contains(artist) {
                        existing.append(artist)
                    }
                    songArtists[id] = existing
                }
                if let rawURL = descriptor["url"] as? String,
                   let parts = URLComponents(string: rawURL),
                   parts.path.contains("/album/"),
                   let albumID = parts.path.split(separator: "/").last.map(String.init),
                   Int(albumID) != nil {
                    songAlbumIDs[id] = albumID
                }
            default:
                continue
            }
        }

        var albums: [AlbumHit] = []
        var seenAlbums = Set<String>()
        for (id, title) in albumTitles {
            let artists = albumArtists[id] ?? []
            guard seenAlbums.insert(id).inserted, !title.isEmpty, !artists.isEmpty else { continue }
            albums.append(AlbumHit(id: id, title: title, artists: artists))
        }

        var songs: [SongHit] = []
        var seenSongs = Set<String>()
        for (id, title) in songTitles {
            let artists = songArtists[id] ?? []
            guard seenSongs.insert(id).inserted, !title.isEmpty, !artists.isEmpty,
                  let albumID = songAlbumIDs[id] else { continue }
            songs.append(SongHit(albumID: albumID, title: title, artists: artists))
        }

        AppLog.log(
            "Motion cover search parsed: albums=\(albums.count) songs=\(songs.count)"
        )
        return (albums, songs)
    }

    private static func parseAlbum(_ html: String) -> AlbumPage? {
        guard let sections = sections(from: html) else { return nil }
        guard let header = sections.first(where: {
            (($0["id"] as? String) ?? "").hasPrefix("album-detail-header")
        }).flatMap({ items($0).first }) else { return nil }
        let descriptor = header["contentDescriptor"] as? [String: Any]
        let id = (descriptor?["identifiers"] as? [String: Any])?["storeAdamID"] as? String ?? ""
        let title = header["title"] as? String ?? ""
        let artists = titles(header["subtitleLinks"])
        let trackItems = sections.filter {
            (($0["id"] as? String) ?? "").hasPrefix("track-list")
        }.flatMap(items)
        let tracks: [(String, TimeInterval)] = trackItems.compactMap { item in
            guard let title = item["title"] as? String else { return nil }
            let duration = (item["duration"] as? Double ?? 0) / 1000
            return (title, duration)
        }
        let tall = videoURL(header["tallVideoArtwork"], key: "motionDetailTall")
        let square = videoURL(header["videoArtwork"], key: "motionDetailSquare")
        return AlbumPage(id: id, title: title, artists: artists, tracks: tracks, tallVideo: tall, squareVideo: square)
    }

    private static func videoURL(_ value: Any?, key: String) -> URL? {
        guard let dictionary = (value as? [String: Any])?["dictionary"] as? [String: Any],
              let crops = dictionary[key] as? [String: Any],
              let raw = crops["video"] as? String,
              let url = URL(string: raw),
              url.scheme == "https" else { return nil }
        return url
    }

    private static func sections(from html: String) -> [[String: Any]]? {
        guard let marker = html.range(of: "id=\"serialized-server-data\""),
              let open = html.range(of: ">", range: marker.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex),
              let json = try? JSONSerialization.jsonObject(
                with: Data(html[open.upperBound..<close.lowerBound].utf8)
              ) else { return nil }
        let pages = json as? [[String: Any]] ?? (json as? [String: Any])?["data"] as? [[String: Any]]
        return (pages?.first?["data"] as? [String: Any])?["sections"] as? [[String: Any]]
    }

    private static func items(_ section: [String: Any]) -> [[String: Any]] {
        section["items"] as? [[String: Any]] ?? []
    }

    private static func titles(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }.filter { !$0.isEmpty }
    }

    // MARK: - 文本匹配

    private static func normalized(_ text: String) -> String {
        let lowered = text.lowercased()
        let allowed = lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E80
        }
        return String(allowed.map { Character(String($0)) })
    }

    private static func plainAlbum(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\s*-\s*(single|ep)$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(plainAlbum(lhs))
        let b = normalized(plainAlbum(rhs))
        return !a.isEmpty && a == b
    }

    private static func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs)
        let b = normalized(rhs)
        return !a.isEmpty && (a == b || a.contains(b) || b.contains(a))
    }

    private static func creditsArtist(_ artists: [String], _ target: String) -> Bool {
        let goal = normalized(target)
        guard !goal.isEmpty else { return false }
        return artists.contains { artist in
            let value = normalized(artist)
            return !value.isEmpty && (value == goal || value.contains(goal) || goal.contains(value))
        }
    }

    // MARK: - HLS 下载

    private struct Variant {
        let url: URL
        let width: Int
        let bandwidth: Int
    }

    private static func download(_ videoURL: URL, session: URLSession) async throws -> Data {
        let (masterData, _) = try await session.data(from: videoURL)
        let master = String(decoding: masterData, as: UTF8.self)
        let playlists = try await playlists(from: master, base: videoURL, session: session)
        for playlist in playlists {
            let (map, segments) = try await mediaSegments(from: playlist, session: session)
            var data = Data()
            if let map {
                data.append(try await bytes(from: map, range: nil, session: session))
            }
            for segment in segments {
                if data.count > maximumBytes { break }
                data.append(try await bytes(from: segment.url, range: segment.range, session: session))
            }
            if !data.isEmpty { return data }
        }
        throw MotionCoverError.unavailable
    }

    private static func playlists(from master: String, base: URL, session: URLSession) async throws -> [URL] {
        let lines = master.split(whereSeparator: \.isNewline).map(String.init)
        var variants: [Variant] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var cursor = index + 1
                while cursor < lines.count, lines[cursor].hasPrefix("#") { cursor += 1 }
                if cursor < lines.count,
                   let url = URL(string: lines[cursor], relativeTo: base)?.absoluteURL {
                    let range = attribute("VIDEO-RANGE", in: line) ?? "SDR"
                    let codecs = attribute("CODECS", in: line) ?? ""
                    let width = Int(String(attribute("RESOLUTION", in: line)?.split(separator: "x").first ?? "")) ?? 0
                    let bandwidth = Int(attribute("AVERAGE-BANDWIDTH", in: line) ?? attribute("BANDWIDTH", in: line) ?? "") ?? 0
                    let supportedCodec = codecs.hasPrefix("hvc1") || codecs.hasPrefix("avc1") || codecs.isEmpty
                    if range == "SDR", supportedCodec, width > 0, width <= 1100, bandwidth <= 5_000_000 {
                        variants.append(Variant(url: url, width: width, bandwidth: bandwidth))
                    }
                }
            }
            index += 1
        }
        variants.sort { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            return lhs.bandwidth > rhs.bandwidth
        }
        return variants.map(\.url)
    }

    private struct MediaSegment {
        let url: URL
        let range: ClosedRange<Int>?
    }

    private static func mediaSegments(
        from playlist: URL,
        session: URLSession
    ) async throws -> (map: URL?, segments: [MediaSegment]) {
        let (playlistData, _) = try await session.data(from: playlist)
        let text = String(decoding: playlistData, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        var mapURL: URL?
        var segments: [MediaSegment] = []
        var pendingRange: ClosedRange<Int>?
        var nextOffset = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = quotedAttribute("URI", in: line) {
                    mapURL = URL(string: uri, relativeTo: playlist)?.absoluteURL
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let value = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                let parts = value.split(separator: "@")
                if let length = Int(parts.first ?? ""), length > 0 {
                    let offset = parts.count > 1 ? (Int(parts[1]) ?? 0) : nextOffset
                    pendingRange = offset...(offset + length - 1)
                    nextOffset = offset + length
                }
            } else if !line.hasPrefix("#"), !line.isEmpty {
                guard let url = URL(string: line, relativeTo: playlist)?.absoluteURL else {
                    pendingRange = nil
                    continue
                }
                segments.append(MediaSegment(url: url, range: pendingRange))
                pendingRange = nil
            }
        }
        return (mapURL, segments)
    }

    private static func bytes(
        from url: URL,
        range: ClosedRange<Int>?,
        session: URLSession
    ) async throws -> Data {
        var request = URLRequest(url: url)
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MotionCoverError.unavailable
        }
        return data
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let range = line.range(of: "\(name)=") else { return nil }
        let rest = line[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " }) ?? rest.endIndex
        return String(rest[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func quotedAttribute(_ name: String, in line: String) -> String? {
        guard let start = line.range(of: "\(name)=\"") else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

private enum MotionCoverError: Error {
    case unavailable
}
