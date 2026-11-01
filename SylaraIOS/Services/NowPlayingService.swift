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
    /// The last cover published to the lock screen, kept outside
    /// `ArtworkImageCache` on purpose: that NSCache evicts under memory
    /// pressure, and rendering a lock-screen video allocates several full-size
    /// frames at once. A rebuild that missed the cache published a payload
    /// without the animated-artwork entries, and the lock screen collapsed out
    /// of its full-screen mode mid-song.
    private var lastArtwork: (songID: UUID, artworkKey: String, image: UIImage)?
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
        if let previous = lastPayloadSignature,
           var existing = infoCenter.nowPlayingInfo,
           Self.hasSameIdentity(previous, as: signature) {
            // Only the live-lyric subtitle moved. Mutating the two text fields
            // keeps the artwork and the animated-artwork object untouched, so
            // the lock screen never leaves its full-screen mode for a lyric
            // line.
            existing[MPMediaItemPropertyTitle] = subtitleLyric.flatMap {
                $0.isEmpty ? nil : $0
            } ?? song.title
            existing[MPMediaItemPropertyArtist] = subtitleLyric?.isEmpty == false
                ? "\(song.title) - \(song.artist)"
                : song.artist
            existing[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
            existing[MPNowPlayingInfoPropertyPlaybackRate] = rate
            infoCenter.nowPlayingInfo = existing
            lastPayloadSignature = signature
            return
        }
        let previousInfo = infoCenter.nowPlayingInfo
        let previousSongID = lastPayloadSignature?.songID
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
        // A cache hit only. The artwork payload is a JPEG kept exactly as the file
        // stored it, so decoding it here would inflate a full-resolution image on
        // the main thread every time the payload is rebuilt — on the first play of
        // a large cover that is a visible freeze, and next to the lock screen
        // payload it is the wrong place to spend it. A miss defers to
        // `scheduleArtworkFallback`, which decodes at the right size off the main
        // thread.
        let artworkImage = ArtworkImageCache.shared.image(for: song)
            ?? lastArtwork.flatMap { cached in
                cached.songID == song.id && cached.artworkKey == song.artworkCacheKey
                    ? cached.image
                    : nil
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
        // A rebuild must never drop the animated artwork just because the cover
        // cache missed. Keep the object already published for this song.
        if previousSongID == song.id, let previousInfo {
            if #available(iOS 26.0, *) {
                Self.preserveAnimatedArtwork(from: previousInfo, to: &info)
            }
        }
        commandCenter.likeCommand.isActive = song.isFavorite
        infoCenter.nowPlayingInfo = info
    }

    /// Two signatures describe the same now-playing item when everything but
    /// the live subtitle matches.
    private static func hasSameIdentity(
        _ previous: PayloadSignature,
        as next: PayloadSignature
    ) -> Bool {
        var a = previous
        var b = next
        a.subtitle = ""
        b.subtitle = ""
        return a == b
    }

    /// Re-publishes the animated artwork of the song that is already playing.
    /// A full payload rebuild replaces the whole dictionary, and the animated
    /// entries are the one part that cannot be recreated cheaply.
    @available(iOS 26.0, *)
    private static func preserveAnimatedArtwork(
        from previous: [String: Any],
        to info: inout [String: Any]
    ) {
        for key in [
            MPNowPlayingInfoProperty1x1AnimatedArtwork,
            MPNowPlayingInfoProperty3x4AnimatedArtwork
        ] where info[key] == nil {
            if let value = previous[key] {
                info[key] = value
            }
        }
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
        artworkFallback?.cancel()
        artworkFallback = Task { @MainActor [weak self] in
            let image = await ArtworkImageCache.shared.decodedArtwork(
                artworkData: artworkData,
                mediaLibraryID: mediaLibraryID,
                maxSide: 900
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
                maxSide: 900
            )
            guard let self, self.lastPayloadSignature?.songID == songID else { return }
            self.rebuildWithArtworkIfCurrent(songID: songID, artworkKey: artworkKey, image: image)
        }
    }

    private func applyArtwork(_ image: UIImage, for song: Song, to info: inout [String: Any]) {
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in
            image
        }
        lastArtwork = (song.id, song.artworkCacheKey, image)
        // The lock screen full-screen effect is gated by its own setting.
        if Self.fullScreenEffectEnabled {
            if #available(iOS 26.0, *) {
                attachAnimatedArtwork(
                    songID: song.id,
                    artworkKey: song.artworkCacheKey,
                    image: image,
                    to: &info
                )
            }
        }
    }

    @available(iOS 26.0, *)
    private func attachAnimatedArtwork(
        songID: UUID,
        artworkKey: String,
        image: UIImage,
        to info: inout [String: Any]
    ) {
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        if !loggedAnimatedArtworkSupport {
            loggedAnimatedArtworkSupport = true
            AppLog.log("Animated artwork supported keys: \(supportedKeys)")
        }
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

    /// Adds the artwork to the payload that is already published, provided the
    /// song has not changed while it was being decoded.
    ///
    /// Takes the song's identity rather than the `@Model` itself: this runs after
    /// an `await`, where the model may already have been invalidated. The
    /// animated artwork is keyed from the same value types, so it is restored
    /// here as well instead of waiting for a full rebuild that may never come.
    /// Attaches artwork to the payload that is already published.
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
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in
            image
        }
        lastArtwork = (songID, artworkKey, image)
        // The fallback used to restore only the static cover. When the rebuild
        // that scheduled it had already dropped the animated entries, the lock
        // screen stayed in its compact layout for the rest of the song.
        if Self.fullScreenEffectEnabled {
            if #available(iOS 26.0, *) {
                attachAnimatedArtwork(
                    songID: songID,
                    artworkKey: artworkKey,
                    image: image,
                    to: &info
                )
            }
        }
        infoCenter.nowPlayingInfo = info
        AppLog.log("Now playing artwork filled for \(artworkKey.prefix(12))")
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
        lastArtwork = nil
        animatedArtworkCache.removeAll()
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
        let cacheKey = "\(songID.uuidString)-\(aspect.rawValue)-\(artworkKey)-\(AnimatedArtworkAspect.rendererVersion)"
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
                AppLog.log("Animated artwork preview requested: \(cacheKey)")
                completion(previewImage)
            },
            videoAssetFileURLRequestHandler: { [weak self] _, completion in
                AppLog.log("Animated artwork video requested: \(cacheKey)")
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
        currentAnimatedArtworkSongID = songID
        trimAnimatedArtworkCache(keeping: songID)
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
