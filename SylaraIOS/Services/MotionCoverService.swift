import AVFoundation
import CoreGraphics
import CoreImage
import Foundation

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
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 90
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        session = URLSession(configuration: configuration)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = support.appendingPathComponent("MotionCovers", isDirectory: true)
    }

    /// 只查本地已缓存的动态封面；锁屏动画封面用它，不发网络请求。
    func cachedAssetURL(for songID: UUID) async -> URL? {
        let destination = directory.appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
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

    /// 把第三方动态封面 mp4 下载到与 Apple Music 相同的缓存槽。
    ///
    /// 只在播放页已经拿不到 Apple motion video 时调用；下次同一首歌直接命中本地文件。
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
                try data.write(to: destination, options: .atomic)
                AppLog.log("Motion cover remote cached: \(destination.lastPathComponent) bytes=\(data.count)")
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

    /// 同步查本地动态封面缓存。播放页切歌/切回封面时先用它，避免先显示静态帧。
    nonisolated static func cachedFileURL(for songID: UUID?) -> URL? {
        guard let songID else { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = support
            .appendingPathComponent("MotionCovers", isDirectory: true)
            .appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 3:4 动态封面合成

    /// 把 1:1 的动态封面合成到 3:4 画布（720×960）。
    ///
    /// 3x4 动态封面 key 要求视频宽高比匹配；网易云兜底的 mp4 是正方形，直接
    /// 交给系统会被忽略而退回静态预览。原做法是把正方形硬贴在 3:4 模糊底上，
    /// 上下边缘是一条笔直横线，和网易云锁屏那种柔和渐隐差别很大。
    ///
    /// 现在改为逐帧合成：前景按静态海报 `makeCoverLayer` 的同一组渐隐曲线
    /// （顶部 15%、底部 17% 的 cover 高度）羽化到模糊底，系统从静态 preview
    /// 切到动态视频时边缘一致，不会出现硬切或跳变。
    nonisolated func composeTallMotion(
        foreground: URL,
        background: URL,
        destination: URL
    ) async -> Bool {
        await Self.renderTallMotion(
            foreground: foreground,
            background: background,
            destination: destination
        )
    }

    private static let tallRenderSize = CGSize(width: 720, height: 960)

    private static func renderTallMotion(
        foreground: URL,
        background: URL,
        destination: URL
    ) async -> Bool {
        let renderSize = tallRenderSize
        do {
            let fgAsset = AVURLAsset(url: foreground)
            let bgAsset = AVURLAsset(url: background)
            guard let fgTrack = try await fgAsset.loadTracks(withMediaType: .video).first,
                  let bgTrack = try await bgAsset.loadTracks(withMediaType: .video).first else {
                return false
            }
            let fgNatural = try await fgTrack.load(.naturalSize)
            let fgPreferred = try await fgTrack.load(.preferredTransform)
            let bgNatural = try await bgTrack.load(.naturalSize)
            let bgPreferred = try await bgTrack.load(.preferredTransform)
            let fgDuration = try await fgAsset.load(.duration)
            guard fgDuration.seconds.isFinite, fgDuration.seconds > 0 else { return false }

            // 前景按比例缩放居中（正方形 → 720×720，上下各留 120pt 模糊底边距）。
            let fgOriented = CGRect(origin: .zero, size: fgNatural).applying(fgPreferred)
            let fgWidth = abs(fgOriented.width)
            let fgHeight = abs(fgOriented.height)
            guard fgWidth > 0, fgHeight > 0 else { return false }
            let fgFit = min(renderSize.width / fgWidth, renderSize.height / fgHeight)
            let fgSize = CGSize(
                width: max(2, (fgWidth * fgFit).rounded(.down)),
                height: max(2, (fgHeight * fgFit).rounded(.down))
            )
            let fgRect = CGRect(
                x: ((renderSize.width - fgSize.width) / 2).rounded(.down),
                y: ((renderSize.height - fgSize.height) / 2).rounded(.down),
                width: fgSize.width,
                height: fgSize.height
            )

            let fgComposition = Self.readerComposition(
                track: fgTrack,
                natural: fgNatural,
                preferred: fgPreferred,
                duration: fgDuration,
                renderSize: fgSize
            )
            let bgDuration = try await bgAsset.load(.duration)
            let bgTime = bgDuration.seconds.isFinite && bgDuration.seconds > 0 ? bgDuration : fgDuration
            let bgComposition = Self.readerComposition(
                track: bgTrack,
                natural: bgNatural,
                preferred: bgPreferred,
                duration: bgTime,
                renderSize: renderSize
            )

            // 背景是静态海报生成的循环视频，每帧画面相同，取第一帧当底图即可。
            let bgReader = try AVAssetReader(asset: bgAsset)
            let bgOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [bgTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
            )
            bgOutput.videoComposition = bgComposition
            bgOutput.alwaysCopiesSampleData = false
            guard bgReader.canAdd(bgOutput) else { return false }
            bgReader.add(bgOutput)
            guard bgReader.startReading(),
                  let bgSample = bgOutput.copyNextSampleBuffer(),
                  let bgBuffer = CMSampleBufferGetImageBuffer(bgSample) else {
                bgReader.cancelReading()
                return false
            }
            let canvas = CGRect(origin: .zero, size: renderSize)
            let bgImage = CIImage(cvPixelBuffer: bgBuffer).cropped(to: canvas)
            bgReader.cancelReading()

            guard let maskImage = Self.tallFeatherMask(renderSize: renderSize, coverRect: fgRect) else {
                return false
            }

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
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(renderSize.width),
                AVVideoHeightKey: Int(renderSize.height),
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_600_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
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

            let context = CIContext(options: [.useSoftwareRenderer: false])
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let fgTranslation = CGAffineTransform(
                translationX: fgRect.minX,
                y: renderSize.height - fgRect.minY - fgRect.height
            )

            var firstPTS: CMTime?
            var lastPTS: CMTime?
            var wroteFrame = false
            var failed = false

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

                guard let pool = adaptor.pixelBufferPool else {
                    failed = true
                    break
                }
                var freeBuffer: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &freeBuffer) == kCVReturnSuccess,
                      let outBuffer = freeBuffer else {
                    failed = true
                    break
                }

                let foregroundImage = CIImage(cvPixelBuffer: fgBuffer)
                    .transformed(by: fgTranslation)
                let composed = foregroundImage
                    .applyingFilter("CIBlendWithMask", parameters: [
                        kCIInputBackgroundImageKey: bgImage,
                        kCIInputMaskImageKey: maskImage
                    ])
                    .cropped(to: canvas)
                context.render(composed, to: outBuffer, bounds: canvas, colorSpace: colorSpace)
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

    /// 给 `AVAssetReader` 用的一层直通 video composition：把轨道按
    /// preferredTransform 摆正并等比缩放到指定画布大小。
    private static func readerComposition(
        track: AVAssetTrack,
        natural: CGSize,
        preferred: CGAffineTransform,
        duration: CMTime,
        renderSize: CGSize
    ) -> AVMutableVideoComposition {
        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let oriented = CGRect(origin: .zero, size: natural).applying(preferred)
        let width = abs(oriented.width)
        let height = abs(oriented.height)
        if width > 0, height > 0 {
            let scale = min(renderSize.width / width, renderSize.height / height)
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

    /// 生成 3:4 画布的羽化蒙版：白色 = 前景视频，黑色 = 背景。
    ///
    /// 渐隐区间与静态海报 `AnimatedArtworkService.makeStaticFrame` 里的
    /// `makeCoverLayer` 完全一致（顶部 15%、底部 17% 的 cover 高度，同一组
    /// 曲线停靠点），保证静态 preview 和动态视频的边缘画面一致。
    private static func tallFeatherMask(renderSize: CGSize, coverRect: CGRect) -> CIImage? {
        let width = Int(renderSize.width)
        let height = Int(renderSize.height)
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 翻成左上角为原点，和静态海报的 UIKit 坐标一致。
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        let topMask = coverRect.height * 0.15
        let bottomMask = coverRect.height * 0.17
        let top = coverRect.minY
        let bottom = coverRect.maxY
        let bottomStart = max(top + topMask, bottom - bottomMask)

        let ramp: [(CGFloat, CGFloat)] = [
            (top, 0),
            (top + topMask * 0.18, 0.08),
            (top + topMask * 0.40, 0.26),
            (top + topMask * 0.66, 0.54),
            (top + topMask * 0.88, 0.80),
            (top + topMask, 1),
            (bottomStart, 1),
            (bottomStart + bottomMask * 0.12, 0.80),
            (bottomStart + bottomMask * 0.34, 0.54),
            (bottomStart + bottomMask * 0.60, 0.26),
            (bottomStart + bottomMask * 0.82, 0.08),
            (bottom, 0)
        ]
        let locations = ramp.map { max(0, min(1, $0.0 / CGFloat(height))) }
        let colors = ramp.map {
            CGColor(red: 1, green: 1, blue: 1, alpha: $0.1)
        } as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: locations
        ) else { return nil }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: CGFloat(height)),
            options: []
        )
        guard let mask = context.makeImage() else { return nil }
        return CIImage(cgImage: mask)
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
        let searchAlbum = try await searchHTML(term: "\(query.album) \(query.artist)", session: session)
        if let parsed = parseSearch(searchAlbum) {
            let albums = parsed.albums.filter {
                sameRelease($0.title, query.album) && creditsArtist($0.artists, query.artist)
            }
            let exact = albums.filter { normalized($0.title) == normalized(query.album) }
            if let video = try await openAlbums((exact.isEmpty ? albums : exact).map(\.id), query: query, session: session) {
                return video
            }
        }
        let searchSong = try await searchHTML(term: "\(query.title) \(query.artist)", session: session)
        if let parsed = parseSearch(searchSong) {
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
        var opened = 0
        for id in ids where opened < 4 {
            opened += 1
            let html = try await page("album/\(id)", session: session)
            guard let album = parseAlbum(html) else {
                AppLog.log("Motion cover album page unparsed: album=\(id)")
                continue
            }
            guard sameRelease(album.title, query.album) || titleMatches(album.title, query.album) else { continue }
            let hasTrack = album.tracks.contains {
                titleMatches($0.title, query.title) && abs($0.duration - query.duration) <= 6
            }
            guard hasTrack else { continue }
            if let url = album.tallVideo ?? album.squareVideo {
                AppLog.log("Motion cover video found: album=\(id)")
                return url
            }
            AppLog.log("Motion cover album matched but no video: album=\(id)")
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
