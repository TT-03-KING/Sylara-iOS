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
    private var loggedAnimatedArtworkSupport = false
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
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: subtitleLyric.flatMap {
                $0.isEmpty ? nil : $0
            } ?? song.title,
            MPMediaItemPropertyArtist: subtitleLyric?.isEmpty == false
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
        let artworkImage: UIImage?
        if let artworkData = song.artworkData,
           let image = UIImage(data: artworkData) {
            artworkImage = image
        } else {
            artworkImage = ArtworkImageCache.shared.image(for: song)
        }
        if let image = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in
                image
            }
            // The lock screen full-screen effect is gated by its own setting.
            // `animatedArtworkEnabled` is the persisted flag that setting writes,
            // so reading it here keeps the two in step.
            let fullScreenEffectEnabled = UserDefaults.standard.object(
                forKey: "sylara.ios.lockScreenFullScreenEffect"
            ) as? Bool
                ?? UserDefaults.standard.object(
                    forKey: "sylara.ios.animatedArtworkEnabled"
                ) as? Bool
                ?? true
            if fullScreenEffectEnabled {
                if #available(iOS 26.0, *) {
                    let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
                    if !loggedAnimatedArtworkSupport {
                        loggedAnimatedArtworkSupport = true
                        AppLog.log("Animated artwork supported keys: \(supportedKeys)")
                    }
                    if supportedKeys.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork),
                       let squareArtwork = animatedArtwork(
                        for: song,
                        image: image,
                        aspect: .square
                       ) {
                        info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = squareArtwork
                    }
                    if supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
                       let tallArtwork = animatedArtwork(
                        for: song,
                        image: image,
                        aspect: .tall
                       ) {
                        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = tallArtwork
                    }
                }
            }
        }
        commandCenter.likeCommand.isActive = song.isFavorite
        infoCenter.nowPlayingInfo = info
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Float) {
        guard var info = infoCenter.nowPlayingInfo else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        infoCenter.nowPlayingInfo = info
    }

    /// True when the system dropped the now playing payload, for example after
    /// the app was suspended for a long time.
    var needsRefresh: Bool {
        infoCenter.nowPlayingInfo == nil
    }

    func clear() {
        artworkWarmup?.cancel()
        artworkWarmup = nil
        currentAnimatedArtworkSongID = nil
        animatedArtworkCache.removeAll()
        commandCenter.likeCommand.isActive = false
        infoCenter.nowPlayingInfo = nil
    }

    @available(iOS 26.0, *)
    private func animatedArtwork(
        for song: Song,
        image: UIImage,
        aspect: AnimatedArtworkAspect
    ) -> Any? {
        let cacheKey = "\(song.id.uuidString)-\(aspect.rawValue)-\(song.artworkCacheKey)-\(AnimatedArtworkAspect.rendererVersion)"
        if let cached = animatedArtworkCache[cacheKey] {
            return cached
        }
        guard let cgImage = image.cgImage else {
            return nil
        }
        let previewImage = AnimatedArtworkService.previewImage(
            from: cgImage,
            aspect: aspect
        ) ?? image
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: cacheKey,
            previewImageRequestHandler: { _, completion in
                completion(previewImage)
            },
            videoAssetFileURLRequestHandler: { _, completion in
                Task {
                    let url = await AnimatedArtworkService.shared.videoURL(
                        for: song.id,
                        artworkKey: song.artworkCacheKey,
                        image: cgImage,
                        aspect: aspect
                    )
                    completion(url)
                }
            }
        )
        animatedArtworkCache[cacheKey] = artwork
        currentAnimatedArtworkSongID = song.id
        trimAnimatedArtworkCache(keeping: song.id)
        scheduleArtworkWarmup(for: song, image: cgImage, aspect: aspect)
        AppLog.log("Animated artwork configured: \(cacheKey)")
        return artwork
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
    /// This used to start an uncancellable task on every update, so skipping
    /// through ten songs queued ten encoders. Only one warmup is kept alive now,
    /// and it is cancelled as soon as the song changes.
    private func scheduleArtworkWarmup(
        for song: Song,
        image: CGImage,
        aspect: AnimatedArtworkAspect
    ) {
        artworkWarmup?.cancel()
        let artworkKey = song.artworkCacheKey
        let songID = song.id
        artworkWarmup = Task { [weak self] in
            // Give the interface a few seconds to settle after a launch before
            // spending a burst of CPU on encoding the lock screen video. The
            // system player asks for the video directly if it needs it sooner.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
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
