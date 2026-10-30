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
        // The full payload is only assembled when the song or one of its
        // describing fields changes: it carries a decoded cover, an artwork
        // provider and — since iOS 26 — an animated artwork object. Rebuilding it
        // on every time tick is what made the lock screen re-sync five times a
        // second.
        let signature = PayloadSignature(
            songID: song.id,
            title: song.title,
            artist: song.artist,
            album: song.album,
            favorite: song.isFavorite,
            artworkKey: song.artworkCacheKey,
            subtitle: subtitleLyric ?? "",
            lyricsCount: lyrics?.count ?? 0,
            fullScreenEffect: Self.fullScreenEffectEnabled
        )
        if signature == lastPayloadSignature, infoCenter.nowPlayingInfo != nil {
            updateElapsed(elapsed, rate: rate)
            return
        }
        lastPayloadSignature = signature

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
            // Cached decode: this used to hit the media library synchronously and
            // decode a 900pt cover on the main thread on every rebuild.
            artworkImage = ArtworkImageCache.shared.image(for: song)
        }
        if let image = artworkImage {
            applyArtwork(image, for: song, to: &info)
        } else {
            // A media-library cover is only in the decode cache after the player
            // has shown it once, so the very first rebuild often has none and the
            // lock screen showed no artwork until the song was skipped away and
            // back. Decode it off the main thread and rebuild once it lands.
            scheduleArtworkFallback(for: song)
        }
        commandCenter.likeCommand.isActive = song.isFavorite
        infoCenter.nowPlayingInfo = info
    }

    /// Decodes a cover the synchronous path could not provide, then rebuilds the
    /// published payload — but only if the same song is still playing.
    private func scheduleArtworkFallback(for song: Song) {
        let songID = song.id
        let mediaID = song.mediaLibraryID
        artworkFallback?.cancel()
        artworkFallback = Task { @MainActor [weak self] in
            var image = await ArtworkImageCache.shared.imageAsync(for: song, maxSide: 900)
            if image == nil, let mediaID,
               let data = MediaLibraryService.artworkData(forPersistentID: mediaID) {
                image = UIImage(data: data)
            }
            guard let self, let image, self.lastPayloadSignature?.songID == songID else {
                return
            }
            // Cached now, so the next rebuild finds it synchronously.
            ArtworkImageCache.shared.store(image, for: song, maxSide: 900)
            self.rebuildWithArtworkIfCurrent(song: song, image: image)
        }
    }

    private func applyArtwork(_ image: UIImage, for song: Song, to info: inout [String: Any]) {
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in
            image
        }
        // The lock screen full-screen effect is gated by its own setting.
        if Self.fullScreenEffectEnabled {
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

    /// Adds the artwork to the payload that is already published, provided the
    /// song has not changed while it was being decoded.
    private func rebuildWithArtworkIfCurrent(song: Song, image: UIImage) {
        guard lastPayloadSignature?.songID == song.id,
              var info = infoCenter.nowPlayingInfo else {
            return
        }
        applyArtwork(image, for: song, to: &info)
        infoCenter.nowPlayingInfo = info
    }

    /// The two fields that actually move during playback.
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

    private static var fullScreenEffectEnabled: Bool {
        UserDefaults.standard.object(
            forKey: SettingKey.lockScreenFullScreenEffect.rawValue
        ) as? Bool
            ?? UserDefaults.standard.object(
                forKey: SettingKey.animatedArtworkEnabled.rawValue
            ) as? Bool
            ?? true
    }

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
        var subtitle: String
        var lyricsCount: Int
        var fullScreenEffect: Bool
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
        lastPayloadSignature = nil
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
            videoAssetFileURLRequestHandler: { [weak self] _, completion in
                let songID = song.id
                let artworkKey = song.artworkCacheKey
                Task { @MainActor [weak self] in
                    // The lock screen wanted this song's video: that is the moment
                    // the (expensive) encoder is worth running at all.
                    self?.scheduleArtworkWarmup(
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
        currentAnimatedArtworkSongID = song.id
        trimAnimatedArtworkCache(keeping: song.id)
        // The warmup used to start here, i.e. for every song the player touched,
        // whether or not the lock screen was ever opened. It now starts the first
        // time the system actually asks for the video.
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
            // settled instead of competing with it.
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
