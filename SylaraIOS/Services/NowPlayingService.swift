import AVFoundation
import MediaPlayer
import UIKit

struct NowPlayingActions {
    var play: () -> Void
    var pause: () -> Void
    var next: () -> Void
    var previous: () -> Void
    var seek: (TimeInterval) -> Void
    var togglePlayPause: () -> Void
    var toggleFavorite: () -> Void
}

@MainActor
final class NowPlayingService {
    private let commandCenter = MPRemoteCommandCenter.shared()
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private var isConfigured = false
    private var animatedArtworkCache: [String: Any] = [:]
    /// How many songs' animated artwork may stay resident at once.
    private static let animatedArtworkCacheLimit = 3
    /// The song whose artwork the single in-flight warmup belongs to, and the
    /// warmup itself, so only one encoder is ever queued.
    private var currentAnimatedArtworkSongID: UUID?
    private var artworkWarmup: Task<Void, Never>?
    /// The deferred cover decode for a song whose artwork was not cached yet.
    private var artworkFallback: Task<Void, Never>?
    private var loggedAnimatedArtworkSupport = false
    /// The static payload currently published, so a time tick can skip the
    /// rebuild instead of decoding the cover again.
    private var lastPayloadSignature: PayloadSignature?
    /// 静态封面对象按 artworkKey 复用：每句歌词都新建 MPMediaItemArtwork 会让
    /// 锁屏反复重载封面、并打断动态封面的渲染。
    private var staticArtworkCache: [String: MPMediaItemArtwork] = [:]
    /// 封面尚未解码出来时的中性占位。
    ///
    /// 关键不是“显示什么”，而是不要把 artwork 键整个省略：系统在本 App 的
    /// payload 缺 artwork 时会沿用上一首的封面，这正是 compact/控制中心显示
    /// 上一首的原因。给一个固定的灰色方块，等解码完成再替换。
    private lazy var placeholderArtwork: MPMediaItemArtwork = {
        let size = CGSize(width: 300, height: 300)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemGray4.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return MPMediaItemArtwork(boundsSize: size) { _ in image }
    }()
    private lazy var lyricsLanguageOption = MPNowPlayingInfoLanguageOption(
        type: .legible,
        languageTag: Locale.current.language.languageCode?.identifier ?? "und",
        characteristics: [
            MPLanguageOptionCharacteristicIsMainProgramContent,
            MPLanguageOptionCharacteristicTranscribesSpokenDialog,
            MPLanguageOptionCharacteristicEasyToRead
        ],
        displayName: "Lyrics",
        identifier: "com.sylara.ios.lyrics"
    )
    private lazy var lyricsLanguageGroup = MPNowPlayingInfoLanguageOptionGroup(
        languageOptions: [lyricsLanguageOption],
        defaultLanguageOption: lyricsLanguageOption,
        allowEmptySelection: true
    )

    func configure(actions: NowPlayingActions) {
        guard !isConfigured else { return }
        isConfigured = true

        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = true
        commandCenter.previousTrackCommand.isEnabled = true
        commandCenter.changePlaybackPositionCommand.isEnabled = true
        commandCenter.likeCommand.isEnabled = true

        commandCenter.playCommand.addTarget { _ in
            Task { @MainActor in actions.play() }
            return .success
        }
        commandCenter.pauseCommand.addTarget { _ in
            Task { @MainActor in actions.pause() }
            return .success
        }
        commandCenter.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in actions.togglePlayPause() }
            return .success
        }
        commandCenter.nextTrackCommand.addTarget { _ in
            Task { @MainActor in actions.next() }
            return .success
        }
        commandCenter.previousTrackCommand.addTarget { _ in
            Task { @MainActor in actions.previous() }
            return .success
        }
        commandCenter.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in actions.seek(event.positionTime) }
            return .success
        }
        commandCenter.likeCommand.addTarget { _ in
            Task { @MainActor in actions.toggleFavorite() }
            return .success
        }
    }

    func update(
        song: Song,
        elapsed: TimeInterval,
        duration: TimeInterval,
        rate: Float,
        lyrics: String?,
        subtitleLyric: String?
    ) {
        // 完整 payload（含解码封面、MPMediaItemArtwork、animated artwork）只在
        // 歌曲身份/封面/歌词文档/动态封面就绪状态变化时重建。逐句变化的字幕
        // 改走 applyNowPlayingText，只原地更新标题/歌手两栏——以前 subtitle
        // 在签名里，每换一句歌词都会重建整个字典并生成新的 MPMediaItemArtwork，
        // 等于每两三秒就让锁屏重载一次封面、打断动态封面。
        let motionCoverAvailable = MotionCoverStore.cachedFileURL(for: song.id) != nil
        let signature = PayloadSignature(
            songID: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            favorite: song.isFavorite,
            artworkKey: song.artworkCacheKey,
            lyricsCount: lyrics?.count ?? 0,
            fullScreenEffect: Self.fullScreenEffectEnabled,
            motionCoverAvailable: motionCoverAvailable
        )
        let subtitle = subtitleLyric.flatMap { $0.isEmpty ? nil : $0 }
        if signature == lastPayloadSignature, var info = infoCenter.nowPlayingInfo {
            if applyNowPlayingText(subtitle: subtitle, song: song, to: &info) {
                // 歌词行变化只改标题/歌手两栏，但这仍是整份 nowPlayingInfo
                // 的写回：必须带上当前 elapsed / rate。沿用系统副本里旧的位置
                // 会让锁屏进度退回上一次写入的时间（再被下一次校准拉回来），
                // 表现就是时间乱跳。
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
                info[MPNowPlayingInfoPropertyPlaybackRate] = rate
                infoCenter.nowPlayingInfo = info
            } else {
                updateElapsed(elapsed, rate: rate)
            }
            return
        }
        lastPayloadSignature = signature

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: subtitle ?? song.title,
            MPMediaItemPropertyArtist: subtitle != nil
                ? "\(song.title) - \(song.artist)"
                : song.artist,
            MPMediaItemPropertyAlbumTitle: song.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed),
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let lyrics, !lyrics.isEmpty {
            info[MPMediaItemPropertyLyrics] = lyrics
            info[MPNowPlayingInfoPropertyAvailableLanguageOptions] = [lyricsLanguageGroup]
            info[MPNowPlayingInfoPropertyCurrentLanguageOptions] = [lyricsLanguageOption]
        }
        // A cache hit only. The artwork payload is a JPEG kept exactly as the file
        // stored it, so decoding it here would inflate a full-resolution image on
        // the main thread every time the payload is rebuilt — on the first play of
        // a large cover that is a visible freeze, and next to the lock screen
        // payload it is the wrong place to spend it. A miss defers to
        // `scheduleArtworkFallback`, which decodes at the right size off the main
        // thread.
        // 只把「2048 全分辨率」那档当作就绪：缓存里可能只有页面背景 600 / 播放页
        // 900 的列表图（解码快、先落缓存），拿它去生成锁屏 3:4 预览与静态循环
        // 视频会被放大 1.5~2 倍，而且 animated artwork / 静态视频都按歌曲缓存，
        // 一旦小图版本先生成就会一直沿用——「同一张专辑有的糊有的清」就是这么来的。
        // 只有小图时先拿它当静态图占位，再异步补 2048，落地后重建换全清版。
        if let image = ArtworkImageCache.shared.lockScreenImage(for: song) {
            applyArtwork(image, for: song, to: &info)
        } else {
            if let small = ArtworkImageCache.shared.image(for: song) {
                info[MPMediaItemPropertyArtwork] = staticArtwork(
                    for: small,
                    artworkKey: song.artworkCacheKey
                )
            } else {
                // 必须放一个中性占位：payload 不带 artwork 键时，锁屏 compact /
                // 控制中心会沿用上一首的封面，直到解码完成才换——这正是“封面是
                // 上一首、全屏是当前首”的来源（全屏走 animated artwork 按 songID
                // 取，所以一直正确）。占位是灰色方块，没有可辨识内容，解码落地后
                // rebuildWithArtworkIfCurrent 立刻替换，视觉上只是一瞬。
                info[MPMediaItemPropertyArtwork] = placeholderArtwork
            }
            scheduleArtworkFallback(for: song)
        }
        commandCenter.likeCommand.isActive = song.isFavorite
        infoCenter.nowPlayingInfo = info
    }

    /// 只更新标题/歌手两栏（歌词行变化时走这里），不碰 artwork。
    @discardableResult
    private func applyNowPlayingText(
        subtitle: String?,
        song: Song,
        to info: inout [String: Any]
    ) -> Bool {
        let title = subtitle ?? song.title
        let artist = subtitle != nil
            ? "\(song.title) - \(song.artist)"
            : song.artist
        let titleChanged = (info[MPMediaItemPropertyTitle] as? String) != title
        let artistChanged = (info[MPMediaItemPropertyArtist] as? String) != artist
        guard titleChanged || artistChanged else { return false }
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = artist
        return true
    }

    /// Decodes a cover the synchronous path could not provide, then rebuilds the
    /// published payload — but only if the same song is still playing.
    ///
    /// Only value types cross into the task. Capturing the `Song` itself meant a
    /// `@Model` object travelled across an `await`: if SwiftData invalidated it (a
    /// save, a background merge) while the decode ran, the next property read was
    /// a fault on a dead object and the app crashed — which is what happened the
    /// first time a media-library song was played.
    private func scheduleArtworkFallback(for song: Song) {
        let songID = song.id
        let artworkKey = song.artworkCacheKey
        // Read the model once, here, while it is certainly valid.
        let artworkData = song.artworkData
        let mediaLibraryID = song.mediaLibraryID
        // An online song has no stored artwork; its cover is on disk, keyed by
        // this address.
        let onlineArtworkURL = song.onlineArtworkURL.flatMap(URL.init(string:))
        artworkFallback?.cancel()
        artworkFallback = Task { @MainActor [weak self] in
            let lockSide = AnimatedArtworkAspect.lockScreenArtworkSide
            let image = await ArtworkImageCache.shared.decodedArtwork(
                artworkData: artworkData,
                mediaLibraryID: mediaLibraryID,
                onlineArtworkURL: onlineArtworkURL,
                maxSide: lockSide
            )
            guard let image else { return }
            // Cache it before anything else. Without this write the decode was
            // thrown away after being attached to the payload, so every rebuild
            // missed again and the lock screen only showed a cover once some other
            // screen had populated the cache — which is why the artwork appeared
            // on the *second* play of a song rather than the first.
            ArtworkImageCache.shared.store(
                image,
                songID: songID,
                artworkKey: artworkKey,
                maxSide: lockSide
            )
            guard let self, self.lastPayloadSignature?.songID == songID else { return }
            self.rebuildWithArtworkIfCurrent(songID: songID, artworkKey: artworkKey, image: image)
        }
    }

    private func staticArtwork(for image: UIImage, artworkKey: String) -> MPMediaItemArtwork {
        // 尺寸进缓存键：小图（600/900）占位与 2048 版本必须分开缓存，否则
        // 2048 到达后仍会命中旧的小图 MPMediaItemArtwork。
        let side = Int(max(image.size.width, image.size.height))
        let key = "\(artworkKey)-\(side)"
        if let cached = staticArtworkCache[key] {
            return cached
        }
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        if staticArtworkCache.count >= Self.animatedArtworkCacheLimit * 2 {
            staticArtworkCache.removeAll()
        }
        staticArtworkCache[key] = artwork
        return artwork
    }

    private func applyArtwork(_ image: UIImage, for song: Song, to info: inout [String: Any]) {
        info[MPMediaItemPropertyArtwork] = staticArtwork(
            for: image,
            artworkKey: song.artworkCacheKey
        )
        // The lock screen full-screen effect is gated by its own setting.
        guard Self.fullScreenEffectEnabled, #available(iOS 26.0, *) else { return }
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        if !loggedAnimatedArtworkSupport {
            loggedAnimatedArtworkSupport = true
            AppLog.log("Animated artwork supported keys: \(supportedKeys)")
        }
        attachAnimatedArtwork(
            songID: song.id,
            artworkKey: song.artworkCacheKey,
            image: image,
            to: &info
        )
    }

    /// 把动画封面（锁屏全屏特效的载体）挂到 payload 上。
    ///
    /// 只依赖 songID 和 artworkKey 两个值，刻意不接收 `Song` 模型：调用方之一
    /// `rebuildWithArtworkIfCurrent` 在 `await` 之后运行，那时模型可能已被
    /// SwiftData 判废，再读属性就是一次死对象 fault。
    @available(iOS 26.0, *)
    private func attachAnimatedArtwork(
        songID: UUID,
        artworkKey: String,
        image: UIImage,
        to info: inout [String: Any]
    ) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        if supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
           let squareArtwork = animatedArtwork(
            songID: songID,
            artworkKey: artworkKey,
            image: image,
            aspect: .square
           ) {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = squareArtwork
        }
        if supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
           let tallArtwork = animatedArtwork(
            songID: songID,
            artworkKey: artworkKey,
            image: image,
            aspect: .tall
           ) {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = tallArtwork
        }
    }

    /// Attaches the decoded cover — static artwork *and* the animated artwork
    /// that carries the lock-screen full-screen effect — to the payload that is
    /// already published, provided the same song is still playing.
    ///
    /// Takes the song's identity (its UUID and artwork key) rather than the
    /// `@Model` itself: this runs after an `await`, where the model may already
    /// have been invalidated. The animated artwork used to be skipped here for
    /// exactly that stated reason, but the effect then vanished on every new
    /// song: the artwork key moves once the cover file lands, lyrics arrive a
    /// second later, and both force a rebuild that walks this path. The lock
    /// screen went full-screen, dropped to compact about two seconds in, and
    /// only returned on the next lyric line's full rebuild. Attaching it costs
    /// nothing — the entries are cached per key, so the second aspect reuses the
    /// first render.
    ///
    /// Internal rather than private so a caller that decoded the cover itself —
    /// the player warms it while a media-library song is being exported — can put
    /// it on screen without rebuilding the whole payload, which the signature
    /// cache would otherwise refuse to do because nothing else about the song
    /// changed.
    func rebuildWithArtworkIfCurrent(
        songID: UUID,
        artworkKey: String,
        image: UIImage
    ) {
        guard lastPayloadSignature?.songID == songID,
              var info = infoCenter.nowPlayingInfo else {
            return
        }
        info[MPMediaItemPropertyArtwork] = staticArtwork(
            for: image,
            artworkKey: artworkKey
        )
        if Self.fullScreenEffectEnabled, #available(iOS 26.0, *) {
            attachAnimatedArtwork(
                songID: songID,
                artworkKey: artworkKey,
                image: image,
                to: &info
            )
        }
        infoCenter.nowPlayingInfo = info
        AppLog.log("Now playing artwork filled for \(artworkKey.prefix(12))")
    }

    /// The two fields that actually move during playback.
    ///
    /// 每次调用都直接写回 elapsed + PlaybackRate——回到 b07d5c9 已验证正常的
    /// 写法。不做节流、也不手动写 `playbackState`：AVPlayer 下系统自己维护
    /// 播放状态，混写会让锁屏按错误的基准重新外推位置（时间乱跳）。
    func updateElapsed(_ elapsed: TimeInterval, rate: Float) {
        guard var info = infoCenter.nowPlayingInfo else {
            // The system dropped the payload (for example after a long suspension)
            // and the next tick only has the moving fields; the full rebuild is
            // requested by whoever owns the player.
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        infoCenter.nowPlayingInfo = info
    }

    /// 锁屏全屏特效恒开。开关已从设置里去掉，没有"关闭"这个状态；保留这个
    /// 常量是为了上面三处调用点不必各写一遍 `#available`。
    private static let fullScreenEffectEnabled = true

    /// Everything the static part of the now playing payload depends on.
    /// A value-typed signature keeps the comparison O(1)-ish instead of diffing
    /// dictionaries that contain closures.
    private struct PayloadSignature: Equatable {
        var songID: UUID
        var title: String
        var artist: String
        var album: String
        var favorite: Bool
        var artworkKey: String
        var lyricsCount: Int
        var fullScreenEffect: Bool
        /// 本地动态封面文件是否已经就绪。就绪状态翻转时要重建 payload：
        /// 首次组装时封面可能还在下载（网易云兜底路径常见），旧的 animated
        /// artwork 会让系统沿用生成的静态循环视频，锁屏就不会变成动态封面。
        var motionCoverAvailable: Bool
    }

    /// True when the system dropped the now playing payload, for example after
    /// the app was suspended for a long time.
    var needsRefresh: Bool {
        infoCenter.nowPlayingInfo == nil
    }

    func clear() {
        artworkWarmup?.cancel()
        artworkWarmup = nil
        artworkFallback?.cancel()
        artworkFallback = nil
        currentAnimatedArtworkSongID = nil
        animatedArtworkCache.removeAll()
        staticArtworkCache.removeAll()
        lastPayloadSignature = nil
        commandCenter.likeCommand.isActive = false
        infoCenter.nowPlayingInfo = nil
    }

    @available(iOS 26.0, *)
    private func animatedArtwork(
        songID: UUID,
        artworkKey: String,
        image: UIImage,
        aspect: AnimatedArtworkAspect
    ) -> Any? {
        // artworkID 带动态封面是否就绪：系统按 artworkID 缓存请求过的视频；
        // 封面从"未就绪"变成"已就绪"时必须换新 ID，系统才会重新调用视频
        // handler 拿到真正的动态 mp4，而不是沿用旧的静态循环视频。
        let motionSuffix = MotionCoverStore.cachedFileURL(for: songID) != nil ? "-motion" : ""
        // 图片边长进 cacheKey：小图（600/900）版本与 2048 版本必须分开缓存，
        // 否则 2048 到了之后会命中旧的小图 animated artwork（糊 preview + 糊视频）。
        let imageSide = image.cgImage.map { max($0.width, $0.height) }
            ?? Int(max(image.size.width, image.size.height))
        let cacheKey = "\(songID.uuidString)-\(aspect.rawValue)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion)\(motionSuffix)-\(imageSide)"
        if let cached = animatedArtworkCache[cacheKey] {
            return cached
        }
        guard let cgImage = image.cgImage else {
            return nil
        }
        let fallbackPreview = AnimatedArtworkService.previewImage(
            from: cgImage,
            aspect: aspect
        ) ?? image
        // 第三方兜底封面（网易云）：系统先显示 preview 再切到动画视频，
        // preview 必须等于真实视频的第一帧，否则每次下拉/上拉锁屏都会看到
        // 一次“静态海报 → 视频首帧”的跳变。这里用按同一路径生成的首帧图。
        if MotionCoverStore.isNormalizedRemoteCover(songID: songID) {
            Task.detached(priority: .utility) {
                await MotionCoverStore.ensurePreviews(for: songID, cover: cgImage)
            }
        }
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: cacheKey,
            previewImageRequestHandler: { _, completion in
                if let matched = MotionCoverStore.cachedPreviewImage(for: songID, aspect: aspect) {
                    completion(matched)
                } else {
                    completion(fallbackPreview)
                }
            },
            videoAssetFileURLRequestHandler: { [weak self] _, completion in
                // 1x1 key 的视频要求 1:1 宽高比：本地缓存命中即可同步返回
                // （与播放页共用 MotionCovers 目录和同一份 cachedFileURL 实现）。
                // 首次下拉锁屏时若还要跨 actor 取缓存，completion 会晚一拍，
                // 系统已经用静态 preview 渲染，表现为"第一次静态、第二次才动态"。
                if aspect == .square, let motionURL = MotionCoverStore.cachedFileURL(for: songID) {
                    completion(motionURL)
                    return
                }
                Task { @MainActor [weak self] in
                    // 播放页已经下载到的动态封面优先给锁屏：同一素材，不额外
                    // 生成静态循环视频。
                    if let motionURL = await MotionCoverStore.shared.cachedAssetURL(for: songID) {
                        if aspect == .tall {
                            // 3x4 key 要求视频宽高比为 3:4（本机只支持这个 key）。
                            // Apple Music 的 tall 素材本身就是 3:4；网易云兜底的
                            // 动态封面是 1:1（720x720/1280x1280），宽高比不匹配会
                            // 被系统忽略并回退静态预览，这里现场合成一个 3:4 版本。
                            if let tallURL = await self?.tallMotionVideoURL(
                                songID: songID,
                                artworkKey: artworkKey,
                                cgImage: cgImage,
                                source: motionURL
                            ) {
                                completion(tallURL)
                                return
                            }
                        } else {
                            completion(motionURL)
                            return
                        }
                    }
                    guard let self else {
                        completion(nil)
                        return
                    }
                    // The lock screen wanted this song's video: that is the moment
                    // the (expensive) encoder is worth running at all.
                    self.scheduleArtworkWarmup(
                        for: songID,
                        artworkKey: artworkKey,
                        image: cgImage,
                        aspect: aspect
                    )
                    let url = await AnimatedArtworkService.shared.videoURL(
                        for: songID,
                        artworkKey: artworkKey,
                        image: cgImage,
                        aspect: aspect
                    )
                    completion(url)
                }
            }
        )
        animatedArtworkCache[cacheKey] = artwork
        currentAnimatedArtworkSongID = songID
        trimAnimatedArtworkCache(keeping: songID)
        // The warmup used to start here, i.e. for every song the player touched,
        // whether or not the lock screen was ever opened. It now starts the first
        // time the system actually asks for the video.
        AppLog.log("Animated artwork configured: \(cacheKey)")
        return artwork
    }

    /// 3:4 锁屏动态封面所需的视频 URL。
    ///
    /// `MPMediaItemAnimatedArtwork` 要求视频宽高比与所挂的 key 一致
    /// （本机只支持 `MPNowPlayingInfoProperty3x4AnimatedArtwork`）。
    /// - 视频本身是 3:4（Apple Music 的 tall 素材）：直接用，跳过静态的裁切/补区；
    /// - 视频是 1:1（网易云 720×720 / 1280×1280）：把静态 P3 布局的中间区换成
    ///   视频内容（放大 1.10、左右各裁 5%、顶部贴齐），底部 300px 镜像倒影
    ///   连续梯度模糊补区与静态一致不动。
    private func tallMotionVideoURL(
        songID: UUID,
        artworkKey: String,
        cgImage: CGImage,
        source: URL
    ) async -> URL? {
        let asset = AVURLAsset(url: source)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           size.width > 0, size.height > 0 {
            let ratio = size.width / size.height
            if abs(ratio - 0.75) < 0.04 {
                return source
            }
        }
        let destination = AppDirectories.animatedArtworkDirectory
            .appendingPathComponent(
                "tallmotion-\(songID.uuidString)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion).mp4"
            )
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        let ok = await MotionCoverStore.shared.composeTallMotion(
            foreground: source,
            destination: destination
        )
        return ok ? destination : nil
    }

    /// Keeps the animated-artwork map from growing without bound. Each entry
    /// holds a full-size preview image and pins the cover's `CGImage`, so an
    /// unbounded map kept every cover of the session in memory.
    private func trimAnimatedArtworkCache(keeping songID: UUID) {
        let prefix = songID.uuidString
        let foreignKeys = animatedArtworkCache.keys.filter { !$0.hasPrefix(prefix) }
        // Compare the *foreign* entries against the limit. The previous version
        // compared the current song's own entry count (at most two, one per
        // aspect) against the limit, so it always returned early and the map never
        // shrank — precisely the unbounded growth this is meant to prevent.
        guard foreignKeys.count > Self.animatedArtworkCacheLimit else {
            return
        }
        // Keep only the current song's entries once the map is over its limit.
        for key in foreignKeys {
            animatedArtworkCache.removeValue(forKey: key)
        }
    }

    /// Pre-generates the lock-screen video off the critical path.
    ///
    /// Started from the system's own video request, not from every payload build:
    /// the encoder is only worth running for a song whose lock screen is actually
    /// being shown. Only one warmup is kept alive, and it is cancelled as soon as
    /// the song changes.
    private func scheduleArtworkWarmup(
        for songID: UUID,
        artworkKey: String,
        image: CGImage,
        aspect: AnimatedArtworkAspect
    ) {
        artworkWarmup?.cancel()
        artworkWarmup = Task { [weak self] in
            // The request itself is already generating the video; the warmup only
            // gets ahead of the next one, so it waits until the immediate work has
            // settled instead of competing with it. 4 秒太久——第二首锁屏要等它。
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            guard self?.currentAnimatedArtworkSongID == songID else { return }
            _ = await AnimatedArtworkService.shared.videoURL(
                for: songID,
                artworkKey: artworkKey,
                image: image,
                aspect: aspect
            )
        }
    }
}
