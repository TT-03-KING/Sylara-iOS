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
            let animatedArtworkEnabled = UserDefaults.standard.object(
                forKey: "sylara.ios.animatedArtworkEnabled"
            ) as? Bool ?? true
            if animatedArtworkEnabled {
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

    func clear() {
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
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: cacheKey,
            previewImageRequestHandler: { size, completion in
                completion(renderedAnimatedArtworkPreview(image, size: size))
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
        Task {
            _ = await AnimatedArtworkService.shared.videoURL(
                for: song.id,
                artworkKey: song.artworkCacheKey,
                image: cgImage,
                aspect: aspect
            )
        }
        AppLog.log("Animated artwork configured: \(cacheKey)")
        return artwork
    }
}

private func renderedAnimatedArtworkPreview(_ image: UIImage, size: CGSize) -> UIImage {
    guard size.width > 0, size.height > 0 else { return image }
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
        let scale = max(
            size.width / max(image.size.width, 1),
            size.height / max(image.size.height, 1)
        )
        let drawSize = CGSize(
            width: image.size.width * scale,
            height: image.size.height * scale
        )
        image.draw(
            in: CGRect(
                x: (size.width - drawSize.width) / 2,
                y: (size.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
        )
    }
}
