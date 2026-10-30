import AVFoundation
import Foundation
import MediaPlayer
import Observation

/// Failures that stop playback from starting, surfaced to the user instead of
/// leaving the UI claiming a song is playing when nothing can be heard.
enum AudioPlayerError: LocalizedError {
    case sessionActivationFailed(Error)

    var errorDescription: String? {
        switch self {
        case .sessionActivationFailed(let underlying):
            return "无法启用音频播放：\(underlying.localizedDescription)"
        }
    }
}

@MainActor
@Observable
final class AudioPlayerService {
    private(set) var currentSong: Song?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var queue: [Song] = []
    private(set) var sourceQueue: [Song] = []
    private(set) var queueTitle = "播放列表"
    private(set) var currentLyricIndex: Int?
    private(set) var lyricsDocument: LyricsDocument = .empty
    private(set) var lyricsState: LyricsLoadState = .loading
    private(set) var lyricsOffset: TimeInterval = 0
    /// Advances every time the position the audio is *actually* at changes on its
    /// own: a seek the player performed, not one the user is dragging towards.
    ///
    /// Views that follow playback (the lyric list) watch this instead of
    /// `currentLyricIndex`: a seek can land inside the line that is already
    /// highlighted, in which case the index never changes, and nothing that only
    /// listens to the index would bring the list back to the playing line.
    private(set) var positionRevision = 0

    /// The songs still to come, in play order, with the current song excluded.
    ///
    /// `queue` is rotated so the current song is first, so the upcoming part is
    /// everything after `currentIndex` and nothing before it.
    var upcomingQueue: [Song] {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return queue }
        let start = queue.index(after: currentIndex)
        guard start < queue.endIndex else { return [] }
        return Array(queue[start...])
    }
    var playbackMode: PlaybackMode {
        didSet {
            UserDefaults.standard.set(playbackMode.rawValue, forKey: Keys.playbackMode)
            rebuildQueue(keepingCurrentSong: true)
        }
    }
    var repeatMode: RepeatMode {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: Keys.repeatMode)
            queueRevision += 1
        }
    }

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let lyricsService: LyricsService
    @ObservationIgnored private let nowPlayingService = NowPlayingService()
    @ObservationIgnored private var avPlayer: AVPlayer?
    @ObservationIgnored private let systemPlayer = MPMusicPlayerController.applicationQueuePlayer
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var systemTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Position of `currentSong` inside `queue`.
    ///
    /// Deliberately observable: views need it to tell the already-played part of
    /// the queue from the upcoming part. `queue` is rotated so the current song
    /// sits first, so without this a "接下来" list rendering the whole array also
    /// showed the current song and everything already played before it.
    private(set) var currentIndex: Int?
    @ObservationIgnored private var pendingNext: (index: Int, songID: UUID?, revision: Int)?
    @ObservationIgnored private var pendingPrevious: (index: Int, songID: UUID?, revision: Int)?
    @ObservationIgnored private var queueRevision = 0
    @ObservationIgnored private var backend: PlaybackBackend = .none
    @ObservationIgnored private var playbackAnchorTime: TimeInterval = 0
    @ObservationIgnored private var playbackAnchorDate: Date?

    /// True from the moment the user grabs the progress bar until the position
    /// they dropped it on is committed and the player has actually arrived there.
    ///
    /// The audio keeps playing during a scrub, so the periodic time observers
    /// keep publishing the *audio* position. Without this flag they overwrote the
    /// previewed position several times a second, which is why the bar and the
    /// readout followed the finger while the highlighted lyric line snapped back
    /// to where the sound still was. Views also read it to tell a user-driven
    /// jump — which has to land instantly — from a normal playback advance, which
    /// animates.
    private(set) var isPreviewingSeek = false

    /// Identifies the seek in flight, so the completion of a seek the user has
    /// already replaced cannot resettle the position.
    @ObservationIgnored private var seekToken = 0
    /// Where the in-flight system-player seek is heading. The ticker reports the
    /// old position until the player has actually moved there.
    @ObservationIgnored private var seekTarget: TimeInterval?
    /// Last track end that was acted on, so the two end-of-track signals do not
    /// both advance the queue.
    @ObservationIgnored private var lastTrackEndHandled: (songID: UUID, at: Date)?
    /// Whether the user was listening when an interruption began. Without this,
    /// a phone call could resume music the user had already paused.
    @ObservationIgnored private var wasPlayingBeforeInterruption = false

    enum LyricsLoadState {
        case loading
        case available
        case unavailable
    }

    private enum PlaybackBackend {
        case none
        case avPlayer
        case systemPlayer
    }

    init(library: LibraryStore, lyricsService: LyricsService) {
        self.library = library
        self.lyricsService = lyricsService
        playbackMode = PlaybackMode(
            rawValue: UserDefaults.standard.string(forKey: Keys.playbackMode) ?? ""
        ) ?? .stableRandom
        repeatMode = RepeatMode(
            rawValue: UserDefaults.standard.string(forKey: Keys.repeatMode) ?? ""
        ) ?? .off

        configureRemoteCommands()
        configureObservers()
    }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, currentTime / duration))
    }

    var hasCurrentSong: Bool {
        currentSong != nil
    }

    /// The song that the next button, a right to left swipe and the automatic
    /// advance at the end of the track will all play.
    var nextQueueSong: Song? {
        guard let index = resolvedNextIndex(), queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    /// The song that a left to right swipe will play.
    var previousQueueSong: Song? {
        guard let index = resolvedPreviousIndex(), queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    func play(song: Song, in songs: [Song], title: String) {
        let normalizedQueue = Song.uniqueList(songs.isEmpty ? [song] : songs)
        sourceQueue = normalizedQueue
        queueTitle = title
        queue = orderedQueue(from: normalizedQueue, keepingFirst: song)
        queueRevision += 1
        currentIndex = queue.firstIndex(where: { $0.id == song.id }) ?? 0
        persistQueueContext()
        playCurrent(startAt: 0, autoplay: true)
    }

    /// Plays a whole collection, choosing the opening song from the play mode.
    ///
    /// The caller used to hand `songs.first` to `play(song:in:title:)`, and
    /// because `orderedQueue` keeps the song it is given at the front and only
    /// shuffles the rest, that made a shuffled mode open on the first track
    /// anyway — the queue order was random but the *starting* song never was.
    /// Picking the opening song here keeps the rule next to `playbackMode`
    /// instead of repeating it in every screen that offers a "play all" button.
    func playAll(in songs: [Song], title: String) {
        let normalized = Song.uniqueList(songs)
        guard let start = startingSong(in: normalized) else { return }
        play(song: start, in: normalized, title: title)
    }

    /// The song a "play all" should begin with.
    private func startingSong(in songs: [Song]) -> Song? {
        switch playbackMode {
        case .sequential:
            // An ordered mode starts where the list does.
            return songs.first
        case .trueRandom, .stableRandom:
            // Both shuffled modes still place the given song first and shuffle the
            // remainder, so the opening track has to be chosen here.
            return songs.randomElement()
        }
    }

    func togglePlayPause() {
        guard currentSong != nil else { return }
        isPlaying ? pause() : resume()
    }

    func resume() {
        guard currentSong != nil else { return }
        do {
            try activateAudioSession()
        } catch {
            AppLog.log("Audio session activation failed during resume: \(error.localizedDescription)")
            library.errorPresentation = AppErrorPresentation(
                title: "播放失败",
                message: error.localizedDescription
            )
            return
        }

        switch backend {
        case .avPlayer:
            avPlayer?.play()
        case .systemPlayer:
            systemPlayer.play()
        case .none:
            if currentSong != nil {
                playCurrent(startAt: currentTime, autoplay: true)
                return
            }
        }
        isPlaying = true
        syncPlaybackAnchor()
        updateNowPlaying()
    }

    /// `recordPlayed` is false for interruptions such as unplugging headphones:
    /// the user did not choose to stop listening, so it should not count as a
    /// play nor rewrite the song's "last played" timestamp.
    func pause(recordPlayed: Bool = true) {
        switch backend {
        case .avPlayer:
            avPlayer?.pause()
        case .systemPlayer:
            systemPlayer.pause()
        case .none:
            break
        }
        isPlaying = false
        playbackAnchorDate = nil
        if recordPlayed {
            markCurrentSongPlayed()
        }
        updateNowPlaying()
    }

    func next() {
        guard !queue.isEmpty else { return }
        guard let next = resolvedNextIndex() else {
            pause()
            return
        }
        playQueueIndex(next)
    }

    /// `restartCurrent` keeps the familiar behaviour of the lock screen
    /// control (restart the song when it has been playing for a while). The
    /// swipe preview passes `false` so the cover it shows is the song that
    /// actually plays.
    func previous(restartCurrent: Bool = true) {
        if restartCurrent, currentTime > 3 {
            seek(to: 0)
            return
        }
        guard !queue.isEmpty, let previousIndex = resolvedPreviousIndex() else { return }
        playQueueIndex(previousIndex)
    }

    func playQueueIndex(_ index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        queueRevision += 1
        playCurrent(startAt: 0, autoplay: true)
    }

    func previewSeek(to time: TimeInterval) {
        isPreviewingSeek = true
        currentTime = min(max(0, time), max(duration, 0))
        syncPlaybackAnchor()
        updateLyricIndex()
    }

    func setLyricsOffset(_ offset: TimeInterval) {
        guard let song = currentSong else { return }
        let newOffset = min(10, max(-10, offset))
        let delta = newOffset - lyricsOffset
        lyricsOffset = newOffset
        UserDefaults.standard.set(
            lyricsOffset,
            forKey: Keys.lyricsOffsetPrefix + song.id.uuidString
        )
        lyricsDocument = shiftedDocument(lyricsDocument, by: delta)
        updateLyricIndex()
    }

    func adjustLyricsOffset(by delta: TimeInterval) {
        setLyricsOffset(lyricsOffset + delta)
    }

    func seek(to time: TimeInterval) {
        let target = min(max(0, time), max(duration, 0))
        currentTime = target
        syncPlaybackAnchor()
        switch backend {
        case .avPlayer:
            // Stay in preview mode until the seek has actually landed. Until then
            // the periodic observer still reports the position the sound is
            // leaving, which would drag the readout and the lyric line back with
            // it for a moment.
            isPreviewingSeek = true
            seekToken += 1
            let token = seekToken
            avPlayer?.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.finishSeeking(token: token)
                }
            }
        case .systemPlayer:
            // The system player starts its own transition to the new position
            // asynchronously and the timer keeps reporting the old one for up to
            // half a second. Releasing the preview immediately let those reports
            // overwrite `currentTime` (and the highlighted line) with the
            // position being left. Only the timer can mark the arrival, because a
            // second seek replaces this one.
            isPreviewingSeek = true
            seekTarget = target
            systemPlayer.currentPlaybackTime = target
        case .none:
            isPreviewingSeek = false
        }
        updateLyricIndex()
        updateNowPlaying()
    }

    /// Takes the position the player actually landed on once a seek is done, so
    /// the readout and the highlighted lyric line describe the audio rather than
    /// the position that was asked for.
    private func finishSeeking(token: Int) {
        guard token == seekToken else { return }
        isPreviewingSeek = false
        guard backend == .avPlayer else { return }
        let seconds = avPlayer?.currentTime().seconds ?? currentTime
        guard seconds.isFinite else { return }
        currentTime = max(0, seconds)
        syncPlaybackAnchor()
        updateLyricIndex()
        positionRevision += 1
        updateNowPlayingElapsed()
    }

    func seek(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func cyclePlaybackMode() {
        let all = PlaybackMode.allCases
        guard let index = all.firstIndex(of: playbackMode) else {
            playbackMode = all[0]
            return
        }
        playbackMode = all[(index + 1) % all.count]
    }

    func cycleRepeatMode() {
        let all = RepeatMode.allCases
        guard let index = all.firstIndex(of: repeatMode) else {
            repeatMode = all[0]
            return
        }
        repeatMode = all[(index + 1) % all.count]
    }

    func restoreLastSessionImmediately(from songs: [Song]) {
        guard currentSong == nil, !songs.isEmpty else { return }

        let lastSongID = UserDefaults.standard.string(forKey: Keys.lastSongID)
            .flatMap(UUID.init(uuidString:))
        let restoredSong = songs.first { $0.id == lastSongID }
            ?? songs.filter { $0.lastPlayedAt != nil }.max { lhs, rhs in
                (lhs.lastPlayedAt ?? .distantPast) < (rhs.lastPlayedAt ?? .distantPast)
            }
        guard let restoredSong else { return }

        let savedQueue = restoredSongsFromDefaults(key: Keys.lastQueueIDs)
        let savedSourceQueue = restoredSongsFromDefaults(key: Keys.lastSourceQueueIDs)
        if savedQueue.contains(where: { $0.id == restoredSong.id }) {
            sourceQueue = savedSourceQueue.isEmpty ? savedQueue : savedSourceQueue
            queue = savedQueue
        } else {
            sourceQueue = songs
            queue = orderedQueue(from: songs, keepingFirst: restoredSong)
        }
        queueRevision += 1
        queueTitle = UserDefaults.standard.string(forKey: Keys.lastQueueTitle) ?? "播放列表"
        currentIndex = queue.firstIndex { $0.id == restoredSong.id } ?? 0
        playCurrent(startAt: 0, autoplay: false)
        updateLyricIndex()
    }

    func restoreLastSession(from songs: [Song]) async {
        restoreLastSessionImmediately(from: songs)
    }

    func refreshCurrentSong() {
        guard let song = currentSong else { return }
        Task {
            await loadLyrics(for: song)
        }
    }

    func refreshNowPlaying() {
        updateNowPlaying()
    }

    func refreshPlaybackState() {
        // A scrub cannot survive the app leaving the foreground, and its gesture
        // is cancelled without `seek(to:)` ever running, so the previewed
        // position would otherwise stay frozen for the rest of the song.
        isPreviewingSeek = false
        seekTarget = nil
        switch backend {
        case .avPlayer:
            isPlaying = avPlayer?.timeControlStatus == .playing
        case .systemPlayer:
            isPlaying = systemPlayer.playbackState == .playing
        case .none:
            break
        }
        if isPlaying {
            syncPlaybackAnchor()
        } else {
            playbackAnchorDate = nil
        }
        // Coming back from the background must stay cheap: only rebuild the
        // full now playing payload when the system dropped it.
        if nowPlayingService.needsRefresh {
            updateNowPlaying()
        } else {
            updateNowPlayingElapsed()
        }
    }

    func toggleCurrentFavorite() {
        guard let song = currentSong else { return }
        library.toggleFavorite(song)
        updateNowPlaying()
    }

    func persistCurrentState() {
        markCurrentSongPlayed()
        if let song = currentSong {
            UserDefaults.standard.set(song.id.uuidString, forKey: Keys.lastSongID)
        }
    }

    func handleDeletedSongs(_ songs: [Song]) {
        let deletedIDs = Set(songs.map(\.id))
        guard !deletedIDs.isEmpty else { return }

        sourceQueue.removeAll { deletedIDs.contains($0.id) }
        queue.removeAll { deletedIDs.contains($0.id) }
        queueRevision += 1
        persistQueueContext()

        if let song = currentSong, deletedIDs.contains(song.id) {
            teardownCurrentBackend()
            currentSong = nil
            currentIndex = nil
            currentTime = 0
            duration = 0
            isPlaying = false
            lyricsDocument = .empty
            lyricsState = .unavailable
            currentLyricIndex = nil
            nowPlayingService.clear()
            UserDefaults.standard.removeObject(forKey: Keys.lastSongID)
        } else if let song = currentSong {
            currentIndex = queue.firstIndex { $0.id == song.id }
        }
    }

    func preciseCurrentTime(at date: Date = Date()) -> TimeInterval {
        // While previewing, the position on screen is the one being dragged to,
        // not the one the sound is at.
        guard !isPreviewingSeek else { return currentTime }
        guard isPlaying, let playbackAnchorDate else {
            return currentTime
        }
        let interpolated = playbackAnchorTime + date.timeIntervalSince(playbackAnchorDate)
        if duration > 0 {
            return min(duration, max(0, interpolated))
        }
        return max(0, interpolated)
    }

    func lyricProgress(
        for line: LyricLine,
        word: LyricWord,
        at time: TimeInterval? = nil
    ) -> Double {
        guard currentSong?.id != nil else { return 0 }
        let referenceTime = time ?? currentTime
        let wordDuration = max(0.02, word.endTime - word.startTime)
        return min(1, max(0, (referenceTime - word.startTime) / wordDuration))
    }

    private func playCurrent(startAt: TimeInterval, autoplay: Bool) {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return }
        let song = queue[currentIndex]
        AppLog.log(
            "Play request: \(song.title), source=\(song.source.rawValue), local=\(song.localPath ?? "nil"), mediaID=\(song.mediaLibraryID ?? "nil"), autoplay=\(autoplay)"
        )
        currentSong = song
        // A fresh start of the same song (repeat-one, or the user replaying it)
        // must be allowed to reach its end again.
        if lastTrackEndHandled?.songID != song.id {
            lastTrackEndHandled = nil
        }
        lyricsOffset = storedLyricsOffset(for: song.id)
        duration = max(song.duration, 0)
        currentTime = min(max(0, startAt), max(duration - 0.1, 0))
        syncPlaybackAnchor()
        // Lyrics of the previous song would otherwise be matched against this
        // song's position until the new document loads.
        lyricsDocument = .empty
        lyricsState = .loading
        currentLyricIndex = nil
        // A seek belonging to the previous song must not bleed into this one.
        isPreviewingSeek = false
        seekTarget = nil
        // The line context of the new song is new even when its index happens to
        // be the same number as the old one's.
        positionRevision += 1

        if song.source == .imported, let url = song.localURL {
            prepareAVPlayer(url: url, song: song, startAt: currentTime, autoplay: autoplay)
        } else if let id = song.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id),
                  let assetURL = item.assetURL {
            prepareAVPlayer(url: assetURL, song: song, startAt: currentTime, autoplay: autoplay)
        } else if let id = song.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id) {
            prepareSystemPlayer(around: song, item: item, startAt: currentTime, autoplay: autoplay)
        } else {
            isPlaying = false
            library.errorPresentation = AppErrorPresentation(
                title: "无法播放",
                message: "歌曲文件不可用，可能已移动、被删除或受系统版权保护。"
            )
        }

        UserDefaults.standard.set(song.id.uuidString, forKey: Keys.lastSongID)
        library.verifyTagsForPlayingSong(song)
        library.preloadArtwork(for: song)
        updateLyricIndex()
        updateNowPlaying()

        Task {
            await loadLyrics(for: song)
        }
    }

    private func prepareAVPlayer(
        url: URL,
        song: Song,
        startAt: TimeInterval,
        autoplay: Bool
    ) {
        AppLog.log("Preparing AVPlayer: \(url.absoluteString)")
        teardownCurrentBackend()
        let item = AVPlayerItem(url: url)
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.handleAVPlayerItemStatus(item, autoplay: autoplay)
            }
        }
        let player = AVPlayer(playerItem: item)
        timeControlObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            Task { @MainActor in
                let playing = player.timeControlStatus == .playing
                guard self?.isPlaying != playing else { return }
                self?.isPlaying = playing
                if playing {
                    self?.syncPlaybackAnchor()
                } else {
                    self?.playbackAnchorDate = nil
                }
                self?.updateNowPlaying()
            }
        }
        player.actionAtItemEnd = .pause
        avPlayer = player
        backend = .avPlayer
        duration = max(song.duration, 0)

        if startAt > 0.25 {
            player.seek(
                to: CMTime(seconds: startAt, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        }

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                self?.handleAVTimeUpdate(time)
            }
        }

        if autoplay {
            do {
                try activateAudioSession()
                player.play()
                isPlaying = true
                syncPlaybackAnchor()
            } catch {
                isPlaying = false
                AppLog.log("AVPlayer start failed: \(error.localizedDescription)")
                library.errorPresentation = AppErrorPresentation(
                    title: "播放失败",
                    message: error.localizedDescription
                )
            }
        } else {
            isPlaying = false
        }
    }

    private func prepareSystemPlayer(
        around song: Song,
        item: MPMediaItem,
        startAt: TimeInterval,
        autoplay: Bool
    ) {
        AppLog.log("Preparing system player: mediaID=\(item.persistentID)")
        teardownCurrentBackend()
        backend = .systemPlayer

        let queueIDs = Set(queue.compactMap(\.mediaLibraryID))
        let resolved = MediaLibraryService.mediaItems(withPersistentIDs: Array(queueIDs))
        let orderedItems = queue.compactMap { queuedSong -> MPMediaItem? in
            guard let id = queuedSong.mediaLibraryID else { return nil }
            return resolved[id]
        }
        let collectionItems = orderedItems.isEmpty ? [item] : orderedItems
        systemPlayer.setQueue(with: MPMediaItemCollection(items: collectionItems))
        systemPlayer.prepareToPlay()
        systemPlayer.currentPlaybackTime = max(0, startAt)

        if autoplay {
            do {
                try activateAudioSession()
                systemPlayer.play()
                isPlaying = true
                syncPlaybackAnchor()
            } catch {
                isPlaying = false
                AppLog.log("System player start failed: \(error.localizedDescription)")
                library.errorPresentation = AppErrorPresentation(
                    title: "播放失败",
                    message: error.localizedDescription
                )
            }
        } else {
            isPlaying = false
        }
        startSystemTimer()
    }

    private func teardownCurrentBackend() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let timeObserver, let avPlayer {
            avPlayer.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        avPlayer?.pause()
        avPlayer = nil
        systemTimer?.invalidate()
        systemTimer = nil
        systemPlayer.stop()
        backend = .none
    }

    private func handleAVPlayerItemStatus(_ item: AVPlayerItem, autoplay: Bool) {
        switch item.status {
        case .readyToPlay:
            AppLog.log("AVPlayerItem ready")
        case .failed:
            let message = item.error?.localizedDescription ?? "unknown AVPlayer error"
            AppLog.log("AVPlayerItem failed: \(message)")

            if let song = currentSong,
               song.source == .mediaLibrary,
               let id = song.mediaLibraryID,
               let mediaItem = MediaLibraryService.mediaItem(withPersistentID: id) {
                AppLog.log("Falling back to system media player for \(song.title)")
                prepareSystemPlayer(
                    around: song,
                    item: mediaItem,
                    startAt: currentTime,
                    autoplay: autoplay || isPlaying
                )
                return
            }

            isPlaying = false
            library.errorPresentation = AppErrorPresentation(
                title: "播放失败",
                message: message
            )
        default:
            break
        }
    }

    private func handleAVTimeUpdate(_ time: CMTime) {
        guard backend == .avPlayer else { return }
        let seconds = time.seconds
        guard seconds.isFinite else { return }

        if !isPreviewingSeek {
            currentTime = max(0, seconds)
            syncPlaybackAnchor()
        }
        if let itemDuration = avPlayer?.currentItem?.duration.seconds,
           itemDuration.isFinite,
           itemDuration > 0 {
            duration = itemDuration
        }
        if !isPreviewingSeek {
            updateLyricIndex()
        }
        updateNowPlayingElapsed()
        checkPlaybackEnd(at: seconds)
    }

    private func startSystemTimer() {
        systemTimer?.invalidate()
        systemTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handleSystemTimeUpdate()
            }
        }
        systemTimer?.tolerance = 0.15
    }

    private func handleSystemTimeUpdate() {
        guard backend == .systemPlayer else { return }
        let time = systemPlayer.currentPlaybackTime
        // A dropped seek is announced by the player landing near its target, so
        // the highlight is re-centre-able again. A timer that reports the old
        // position for the rest of the song would leave `isPreviewingSeek` stuck.
        if let target = seekTarget, time.isFinite, abs(time - target) < 0.5 {
            seekTarget = nil
            isPreviewingSeek = false
            positionRevision += 1
        }
        if !isPreviewingSeek, time.isFinite, time >= 0 {
            currentTime = time
        }
        isPlaying = systemPlayer.playbackState == .playing
        if !isPreviewingSeek {
            syncPlaybackAnchor()
        }
        if let item = systemPlayer.nowPlayingItem {
            if item.playbackDuration > 0 {
                duration = item.playbackDuration
            }
            syncSystemNowPlayingItem(item)
        }
        if !isPreviewingSeek {
            updateLyricIndex()
        }
        updateNowPlayingElapsed()
    }

    private func syncSystemNowPlayingItem(_ item: MPMediaItem) {
        let id = String(item.persistentID)
        guard let index = queue.firstIndex(where: { $0.mediaLibraryID == id }),
              currentIndex != index else {
            return
        }
        currentIndex = index
        currentSong = queue[index]
        duration = max(queue[index].duration, 0)
        Task {
            await loadLyrics(for: queue[index])
        }
    }

    private func checkPlaybackEnd(at time: TimeInterval) {
        guard duration > 0, time >= duration - 0.22 else { return }
        handleTrackEnded()
    }

    /// Reaching the end is detected twice: the periodic time observer notices
    /// `time >= duration - 0.22`, and `AVPlayerItemDidPlayToEndTime` fires as
    /// well. Both used to run the advance, so a single track end could start the
    /// next song, or restart the current one in repeat-one, more than once. The
    /// guard collapses those into one advance per song ending.
    private func handleTrackEnded() {
        guard let song = currentSong else { return }
        let now = Date()
        if let last = lastTrackEndHandled,
           last.songID == song.id,
           now.timeIntervalSince(last.at) < 1.0 {
            return
        }
        lastTrackEndHandled = (song.id, now)

        library.updatePlaybackState(for: song, completed: true)

        if repeatMode == .one {
            restartCurrentSong()
            return
        }

        guard let next = resolvedNextIndex(), queue.indices.contains(next) else {
            pause()
            seek(to: duration)
            return
        }
        playQueueIndex(next)
    }

    /// Restarts the current track from the top for repeat-one.
    ///
    /// Seeking through the normal path and then calling `resume()` relied on the
    /// time observer to notice the restart, which is what allowed the end
    /// detection to fire again immediately.
    private func restartCurrentSong() {
        currentTime = 0
        syncPlaybackAnchor()
        switch backend {
        case .avPlayer:
            avPlayer?.seek(
                to: .zero,
                toleranceBefore: .zero,
                toleranceAfter: .zero
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.repeatMode == .one else { return }
                    self.avPlayer?.play()
                    self.isPlaying = true
                    self.syncPlaybackAnchor()
                    self.updateNowPlaying()
                }
            }
        case .systemPlayer:
            systemPlayer.currentPlaybackTime = 0
            systemPlayer.play()
            isPlaying = true
            syncPlaybackAnchor()
        case .none:
            playCurrent(startAt: 0, autoplay: true)
            return
        }
        isPreviewingSeek = false
        seekTarget = nil
        updateLyricIndex()
        positionRevision += 1
    }

    /// Index that the next button, swipe and automatic advance will use. In
    /// random mode the choice is made once and remembered, so the song shown in
    /// the mini player preview is always the song that plays.
    private func resolvedNextIndex() -> Int? {
        if let pending = pendingNext,
           pending.revision == queueRevision,
           pending.songID == currentSong?.id,
           pending.index != currentIndex,
           queue.indices.contains(pending.index) {
            return pending.index
        }
        let index = computeNextIndex()
        pendingNext = index.map { ($0, currentSong?.id, queueRevision) }
        return index
    }

    private func resolvedPreviousIndex() -> Int? {
        if let pending = pendingPrevious,
           pending.revision == queueRevision,
           pending.songID == currentSong?.id,
           pending.index != currentIndex,
           queue.indices.contains(pending.index) {
            return pending.index
        }
        let index = computePreviousIndex()
        pendingPrevious = index.map { ($0, currentSong?.id, queueRevision) }
        return index
    }

    private func computeNextIndex() -> Int? {
        guard !queue.isEmpty, let currentIndex else { return nil }
        if queue.count == 1 {
            return repeatMode == .off ? nil : 0
        }

        switch playbackMode {
        case .trueRandom:
            return randomIndex(excluding: currentIndex)
        case .stableRandom, .sequential:
            if currentIndex + 1 < queue.count {
                return currentIndex + 1
            }
            return repeatMode == .off ? nil : 0
        }
    }

    private func computePreviousIndex() -> Int? {
        guard !queue.isEmpty, let currentIndex else { return nil }
        if queue.count == 1 {
            return repeatMode == .off ? nil : 0
        }

        switch playbackMode {
        case .trueRandom:
            return randomIndex(excluding: currentIndex)
        case .stableRandom, .sequential:
            if currentIndex > 0 {
                return currentIndex - 1
            }
            return repeatMode == .off ? nil : queue.count - 1
        }
    }

    private func randomIndex(excluding index: Int) -> Int {
        guard queue.count > 1 else { return 0 }
        var candidate = index
        while candidate == index {
            candidate = Int.random(in: queue.indices)
        }
        return candidate
    }

    private func orderedQueue(from songs: [Song], keepingFirst song: Song) -> [Song] {
        guard playbackMode != .sequential else {
            return songs
        }
        var shuffled = songs.filter { $0.id != song.id }.shuffled()
        shuffled.insert(song, at: 0)
        return shuffled
    }

    private func rebuildQueue(keepingCurrentSong: Bool) {
        guard let song = currentSong ?? sourceQueue.first else { return }
        queue = orderedQueue(from: sourceQueue, keepingFirst: song)
        queueRevision += 1
        if keepingCurrentSong, let index = queue.firstIndex(where: { $0.id == song.id }) {
            currentIndex = index
        } else {
            currentIndex = 0
        }
        persistQueueContext()
    }

    private func persistQueueContext() {
        UserDefaults.standard.set(queueTitle, forKey: Keys.lastQueueTitle)
        UserDefaults.standard.set(queue.map { $0.id.uuidString }, forKey: Keys.lastQueueIDs)
        UserDefaults.standard.set(sourceQueue.map { $0.id.uuidString }, forKey: Keys.lastSourceQueueIDs)
    }

    private func restoredSongsFromDefaults(key: String) -> [Song] {
        guard let ids = UserDefaults.standard.stringArray(forKey: key) else { return [] }
        let allSongs = (try? library.fetchSongs()) ?? []
        var lookup: [UUID: Song] = [:]
        for song in allSongs {
            lookup[song.id] = song
        }
        return ids.compactMap { UUID(uuidString: $0) }.compactMap { lookup[$0] }
    }

    private func updateLyricIndex() {
        let nextIndex = lyricsDocument.lineIndex(at: currentTime)
        guard nextIndex != currentLyricIndex else { return }
        currentLyricIndex = nextIndex
        updateNowPlaying()
    }

    private func syncPlaybackAnchor(at date: Date = Date()) {
        playbackAnchorTime = currentTime
        playbackAnchorDate = date
    }

    private func loadLyrics(for song: Song) async {
        let document = await lyricsService.lyrics(for: song)
        guard currentSong?.id == song.id else { return }
        lyricsOffset = storedLyricsOffset(for: song.id)
        lyricsDocument = shiftedDocument(document, by: lyricsOffset)
        lyricsState = document.lines.isEmpty ? .unavailable : .available
        updateLyricIndex()
        updateNowPlaying()
    }

    private func storedLyricsOffset(for songID: UUID) -> TimeInterval {
        UserDefaults.standard.double(forKey: Keys.lyricsOffsetPrefix + songID.uuidString)
    }

    private func shiftedDocument(
        _ document: LyricsDocument,
        by offset: TimeInterval
    ) -> LyricsDocument {
        guard offset != 0 else { return document }
        let lines = document.lines.map { line in
            LyricLine(
                id: line.id,
                startTime: max(0, line.startTime + offset),
                endTime: max(0, line.endTime + offset),
                text: line.text,
                translation: line.translation,
                words: line.words.map { word in
                    LyricWord(
                        id: word.id,
                        startTime: max(0, word.startTime + offset),
                        endTime: max(0, word.endTime + offset),
                        text: word.text
                    )
                },
                sourceOrder: line.sourceOrder
            )
        }
        return LyricsDocument(metadata: document.metadata, lines: lines)
    }

    private func markCurrentSongPlayed() {
        guard let song = currentSong else { return }
        library.markPlayed(song)
    }

    private func updateNowPlaying() {
        guard let song = currentSong else {
            nowPlayingService.clear()
            return
        }
        nowPlayingService.update(
            song: song,
            elapsed: currentTime,
            duration: duration,
            rate: isPlaying ? 1 : 0,
            lyrics: systemLyrics,
            subtitleLyric: currentLyricText
        )
    }

    private var currentLyricText: String? {
        guard let index = currentLyricIndex,
              lyricsDocument.lines.indices.contains(index) else {
            return nil
        }
        let text = lyricsDocument.lines[index].text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private var systemLyrics: String? {
        guard let song = currentSong else { return nil }
        if lyricsDocument.lines.count == 1,
           let line = lyricsDocument.lines.first,
           line.text == song.title,
           line.translation == song.displayArtist {
            return nil
        }

        let lines = lyricsDocument.lines.compactMap { line -> String? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            if let translation = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translation.isEmpty {
                return "\(text)\n\(translation)"
            }
            return text
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    private func updateNowPlayingElapsed() {
        nowPlayingService.updateElapsed(currentTime, rate: isPlaying ? 1 : 0)
    }

    /// Prepares the playback audio session.
    ///
    /// Failing to *activate* the session is a hard error: the player would
    /// report itself as playing while producing no sound. Failing to set the
    /// category is only logged, because the session may already be usable.
    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
            } catch {
                AppLog.log(
                    "AVAudioSession setCategory failed, continuing with current category: \(error.localizedDescription)"
                )
            }
        }
        do {
            try session.setActive(true)
        } catch {
            AppLog.log("AVAudioSession setActive failed: \(error.localizedDescription)")
            throw AudioPlayerError.sessionActivationFailed(error)
        }
        AppLog.log("AVAudioSession activated")
    }

    private func configureRemoteCommands() {
        nowPlayingService.configure(
            actions: NowPlayingActions(
                play: { [weak self] in self?.resume() },
                pause: { [weak self] in self?.pause() },
                next: { [weak self] in self?.next() },
                previous: { [weak self] in self?.previous() },
                seek: { [weak self] time in self?.seek(to: time) },
                togglePlayPause: { [weak self] in self?.togglePlayPause() },
                toggleFavorite: { [weak self] in self?.toggleCurrentFavorite() }
            )
        )
    }

    private func configureObservers() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                // The comparison happens inside the main-actor task: the closure
                // itself is not isolated, so touching `avPlayer` here would cross
                // an isolation boundary.
                Task { @MainActor in
                    guard let item = notification.object as? AVPlayerItem,
                          item === self?.avPlayer?.currentItem else {
                        return
                    }
                    self?.handleTrackEnded()
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    guard let item = notification.object as? AVPlayerItem,
                          item === self?.avPlayer?.currentItem else {
                        return
                    }
                    // Playback failed rather than finished, so it does not count
                    // as a play.
                    self?.pause(recordPlayed: false)
                    self?.library.errorPresentation = AppErrorPresentation(
                        title: "播放中断",
                        message: "当前歌曲无法继续播放，文件可能已损坏或暂时不可用。"
                    )
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    self?.handleInterruption(notification)
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                Task { @MainActor in
                    self?.handleRouteChange(notification)
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: .favoriteStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let songIDs = notification.userInfo?[
                    Notification.Name.favoriteChangedSongIDsKey
                ] as? [UUID] else {
                    return
                }
                Task { @MainActor in
                    guard let currentSongID = self?.currentSong?.id,
                          songIDs.contains(currentSongID) else {
                        return
                    }
                    self?.updateNowPlaying()
                }
            }
        )
    }

    private func handleInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }

        if type == .began {
            // Remember whether the user was actually listening, so an
            // interruption that ends does not start music they had paused.
            wasPlayingBeforeInterruption = isPlaying
            isPlaying = false
            playbackAnchorDate = nil
            updateNowPlaying()
        } else if type == .ended {
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            let shouldResume = wasPlayingBeforeInterruption
            wasPlayingBeforeInterruption = false
            if options.contains(.shouldResume), shouldResume {
                resume()
            }
        }
    }

    private func handleRouteChange(_ notification: Notification) {
        guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
              reason == .oldDeviceUnavailable else {
            return
        }
        // Headphones were unplugged: stop the audio, but do not treat it as the
        // user having listened to the song.
        pause(recordPlayed: false)
    }
}

private enum Keys {
    static let playbackMode = "sylara.ios.playbackMode"
    static let repeatMode = "sylara.ios.repeatMode"
    static let lastSongID = "sylara.ios.lastSongID"
    static let lastQueueIDs = "sylara.ios.lastQueueIDs"
    static let lastSourceQueueIDs = "sylara.ios.lastSourceQueueIDs"
    static let lastQueueTitle = "sylara.ios.lastQueueTitle"
    static let lyricsOffsetPrefix = "sylara.ios.lyricsOffset."
}
