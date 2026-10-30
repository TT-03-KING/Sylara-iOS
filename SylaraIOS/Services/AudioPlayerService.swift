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
            UserDefaults.standard.set(playbackMode.rawValue, forKey: SettingKey.playbackMode.rawValue)
            rebuildQueue(keepingCurrentSong: true)
        }
    }
    var repeatMode: RepeatMode {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: SettingKey.repeatMode.rawValue)
            queueRevision += 1
        }
    }

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let lyricsService: LyricsService
    @ObservationIgnored private let nowPlayingService = NowPlayingService()
    @ObservationIgnored private var avPlayer: AVPlayer?
    /// URL of the item currently loaded, so a seek can rebuild the player.
    ///
    /// Seeking in place on a compressed file served over `ipod-library://` does
    /// not reliably move the audio: the player's clock jumps to the requested time
    /// and reports `completed == true`, while the decoder keeps outputting from
    /// where it was. Re-creating the item and starting it at the target is the
    /// reliable way to reposition, and it needs the URL kept from load time.
    @ObservationIgnored private var currentMediaURL: URL?
    @ObservationIgnored private let systemPlayer = MPMusicPlayerController.applicationQueuePlayer
    /// The persistent ids last handed to `setQueue(with:)`, in order.
    ///
    /// The system player cannot be asked what is in its queue, so this is the only
    /// way to know whether the current queue can be reused (see
    /// `prepareSystemPlayer`). Cleared on teardown.
    @ObservationIgnored private var systemQueueIDs: [MPMediaEntityPersistentID] = []
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var systemTimer: Timer?
    /// Built once per lyrics document: the lock-screen lyrics field is a long
    /// string and the now playing payload asks for it on every rebuild.
    @ObservationIgnored private var cachedSystemLyrics: CachedSystemLyrics?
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
    /// True while a media-library song is being exported to a local copy.
    ///
    /// The export is the only visible delay in the media-cache design; the player
    /// has no sound to play until it finishes, so the interface says so instead of
    /// showing a paused-looking transport.
    private(set) var isPreparingMedia = false
    /// True while the player is waiting for its buffer instead of producing
    /// sound. Kept apart from `isPlaying` so the interface can say "缓冲中"
    /// rather than claiming a paused song is playing.
    private(set) var isBuffering = false
    /// Playback speed the user picked. 1 is normal.
    private(set) var rate: Double = 1.0
    /// Sleep timer, when one is armed.
    private(set) var sleepTimerEndDate: Date?
    @ObservationIgnored private var sleepTimer: Timer?

    /// Identifies the seek in flight, so the completion of a seek the user has
    /// already replaced cannot resettle the position.
    @ObservationIgnored private var seekToken = 0
    /// Where the in-flight system-player seek is heading. The ticker reports the
    /// old position until the player has actually moved there.
    @ObservationIgnored private var seekTarget: TimeInterval?
    /// When the system-player seek was issued, so a seek that is silently ignored
    /// cannot leave the preview set for the rest of the song.
    @ObservationIgnored private var systemSeekStartedAt: TimeInterval = 0
    /// Before this uptime, `nowPlayingItem` reports are ignored.
    ///
    /// The system player keeps reporting the track it is leaving for a moment after
    /// a programmatic change. Acting on those reports set `currentSong` back to the
    /// previous song, which is why every track change snapped to the same one.
    @ObservationIgnored private var systemSwitchGuardUntil: TimeInterval = 0
    /// An AVPlayer seek has been requested and has not reported back yet.
    ///
    /// Kept apart from `isPreviewingSeek`, which is also true while the finger is
    /// down and no seek exists yet: only an in-flight seek should stop the periodic
    /// observer from publishing the audio position.
    @ObservationIgnored private var isSeekInFlight = false
    /// Force-finishes a seek whose completion block never runs.
    @ObservationIgnored private var seekWatchdog: Task<Void, Never>?
    /// Whether the song was playing when the in-flight seek paused it.
    ///
    /// `seek(to:)` pauses before moving so the decoder flushes; this is what the
    /// completion — and the watchdog, if the completion never arrives — uses to
    /// decide whether to resume.
    @ObservationIgnored private var pendingSeekWasPlaying = false
    /// A player rebuild started by a drag is still settling.
    @ObservationIgnored private var isRebuildingForSeek = false
    /// When the last seek request was accepted, for gesture coalescing.    ///
    /// `systemUptime` rather than `CACurrentMediaTime()`: it is monotonic, comes
    /// from Foundation, and keeps this file free of a QuartzCore import.
    @ObservationIgnored private var lastSeekRequestTime: TimeInterval = 0
    /// Two seek requests closer together than this are one gesture.
    private static let seekCoalesceWindow: TimeInterval = 0.35
    /// Consecutive ticks that have reported the end of the track.
    @ObservationIgnored private var nearEndTickCount = 0
    /// Position to apply once the current item reports `.readyToPlay`.
    @ObservationIgnored private var pendingStartAt: TimeInterval = 0
    /// Whether playback should start once that position has been applied.
    @ObservationIgnored private var pendingAutoplay = false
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
            rawValue: UserDefaults.standard.string(forKey: SettingKey.playbackMode.rawValue) ?? ""
        ) ?? .stableRandom
        repeatMode = RepeatMode(
            rawValue: UserDefaults.standard.string(forKey: SettingKey.repeatMode.rawValue) ?? ""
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
            // Resume at the user's speed rather than at a hard-coded 1×.
            avPlayer?.rate = Float(rate)
        case .systemPlayer:
            // `MPMusicPlayerController` has no rate control; the row is disabled.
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
        isBuffering = false
        playbackAnchorDate = nil
        if recordPlayed {
            markCurrentSongPlayed()
        }
        updateNowPlaying()
    }

    /// Sets the playback speed. Takes effect immediately while playing.
    func setRate(_ newRate: Double) {
        let clamped = min(2.0, max(0.5, (newRate * 4).rounded() / 4))
        rate = clamped
        if isPlaying, backend == .avPlayer {
            avPlayer?.rate = Float(clamped)
        }
        updateNowPlaying()
    }

    /// Arms (or clears, with `nil`) the sleep timer. When it fires the player
    /// pauses and the timer disarms itself.
    func setSleepTimer(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        guard let minutes, minutes > 0 else {
            sleepTimerEndDate = nil
            return
        }
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEndDate = end
        let timer = Timer(timeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sleepTimer = nil
                self.sleepTimerEndDate = nil
                self.pause(recordPlayed: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
    }

    func cancelSleepTimer() {
        setSleepTimer(minutes: nil)
    }

    /// Fades the current audio out and pauses.
    ///
    /// Stopping the audio outright on a pause click produces a click on the way
    /// out; the sleep timer and the app leaving the foreground both want the
    /// quieter version. `AVPlayer` only exposes `volume` (there is no fade-aware
    /// variant), so the ramp is stepped on the main run loop.
    func pauseWithFade(duration: TimeInterval = 0.25) {
        switch backend {
        case .avPlayer:
            guard let avPlayer, avPlayer.timeControlStatus == .playing else {
                pause(recordPlayed: false)
                return
            }
            let steps = 10
            let interval = duration / Double(steps)
            for step in 1...steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(step)) { [weak self] in
                    guard let self, let player = self.avPlayer else { return }
                    if step == steps {
                        self.pause(recordPlayed: false)
                        player.volume = 1
                    } else {
                        player.volume = Float(steps - step) / Float(steps)
                    }
                }
            }
        case .systemPlayer, .none:
            pause(recordPlayed: false)
        }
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

    /// The progress bar is being dragged: the position on screen is the finger's,
    /// not the audio's.
    func previewSeek(to time: TimeInterval) {
        isPreviewingSeek = true
        currentTime = min(max(0, time), max(duration, 0))
        syncPlaybackAnchor()
        updateLyricIndex()
    }

    /// Abandons a scrub that never turned into a seek.
    ///
    /// The progress bar sets the preview on touch-down and commits it on
    /// touch-up. If that touch-up never arrives — the gesture is cancelled
    /// because the player is dismissed, the view is rebuilt underneath the
    /// finger, or the app is interrupted — the preview flag used to stay `true`
    /// for the rest of the song. From then on the periodic observer ignored every
    /// real position, so the highlight stayed frozen where the finger left it
    /// while the audio kept playing: the lyrics were permanently out of step until
    /// the song changed. This is the recovery path for exactly that.
    func cancelSeekPreview() {
        guard isPreviewingSeek, !isSeekInFlight, seekTarget == nil else { return }
        AppLog.log("Seek preview abandoned at \(String(format: "%.2f", currentTime))s, resyncing")
        isPreviewingSeek = false
        resyncPositionFromBackend()
    }

    /// Re-reads the position the audio is actually at, so the lyric line and the
    /// readout describe the sound again.
    private func resyncPositionFromBackend() {
        switch backend {
        case .avPlayer:
            if let seconds = avPlayer?.currentTime().seconds, seconds.isFinite {
                currentTime = max(0, seconds)
            }
        case .systemPlayer:
            let seconds = systemPlayer.currentPlaybackTime
            if seconds.isFinite, seconds >= 0 {
                currentTime = seconds
            }
        case .none:
            break
        }
        syncPlaybackAnchor()
        updateLyricIndex()
        positionRevision += 1
        updateNowPlayingElapsed()
    }

    func setLyricsOffset(_ offset: TimeInterval) {
        guard let song = currentSong else { return }
        let newOffset = min(10, max(-10, offset))
        let delta = newOffset - lyricsOffset
        lyricsOffset = newOffset
        UserDefaults.standard.set(
            lyricsOffset,
            forKey: SettingKey.lyricsOffset(songID: song.id)
        )
        lyricsDocument = shiftedDocument(lyricsDocument, by: delta)
        updateLyricIndex()
    }

    func adjustLyricsOffset(by delta: TimeInterval) {
        setLyricsOffset(lyricsOffset + delta)
    }

    func seek(to time: TimeInterval) {
        let target = min(max(0, time), max(duration, 0))
        // One seek per gesture.
        //
        // Rebuilding the player on a drop changes `isPlaying`, which SwiftUI
        // observes; the resulting body re-evaluation re-installs the progress bar's
        // drag gesture, and a finger that is still down delivers a *second*
        // `onEnded` from the fresh gesture — with a new position, because the bar
        // may have been laid out again in between. That is why dragging to the same
        // spot produced different audio each time. Seek requests that arrive while
        // a rebuild is running, or immediately after one, are the same gesture and
        // are ignored.
        let now = ProcessInfo.processInfo.systemUptime
        if isRebuildingForSeek {
            AppLog.log(
                "Seek ignored (rebuild in flight): \(String(format: "%.2f", target))s"
            )
            return
        }
        if now - lastSeekRequestTime < Self.seekCoalesceWindow {
            AppLog.log(
                "Seek ignored (coalesced, \(String(format: "%.3f", now - lastSeekRequestTime))s since last): "
                    + "\(String(format: "%.2f", target))s"
            )
            return
        }
        lastSeekRequestTime = now
        currentTime = target
        syncPlaybackAnchor()
        switch backend {
        case .avPlayer:
            // In-place seek, on the item that is already `.readyToPlay`.
            //
            // Rebuilding the item on every drop looked like the robust option, but
            // a freshly created item is `.unknown` and drops the seek it is given —
            // the audio restarted at 0 while the clock showed the target. The item
            // that is already playing can be seeked directly, and that is the only
            // variant that actually moves the decoder.
            guard let item = avPlayer?.currentItem, item.status == .readyToPlay else {
                AppLog.log(
                    "Seek deferred (item not ready: \(String(describing: avPlayer?.currentItem?.status.rawValue))), "
                        + "target \(String(format: "%.2f", target))s"
                )
                pendingStartAt = target
                isPreviewingSeek = true
                return
            }
            seekInPlace(to: target)
        case .systemPlayer:
            // The system player starts its own transition to the new position
            // asynchronously and the timer keeps reporting the old one for up to
            // half a second. Releasing the preview immediately let those reports
            // overwrite `currentTime` (and the highlighted line) with the
            // position being left. Only the timer can mark the arrival, because a
            // second seek replaces this one.
            isPreviewingSeek = true
            seekTarget = target
            systemSeekStartedAt = ProcessInfo.processInfo.systemUptime
            systemPlayer.currentPlaybackTime = target
        case .none:
            isPreviewingSeek = false
        }
        updateLyricIndex()
        // A seek that needed no player work (no backend, or a paused system
        // player) still has to move the list: the index alone is not enough when
        // the drop point stayed inside the current line.
        if !isPreviewingSeek {
            positionRevision += 1
        }
        updateNowPlaying()
    }

    /// In-place seek.
    ///
    /// Only ever called for an item that is `.readyToPlay`. Pause first so the
    /// decoder flushes, seek with a small tolerance, then resume from whatever the
    /// player reports.
    private func seekInPlace(to target: TimeInterval) {
        isPreviewingSeek = true
        seekToken += 1
        let token = seekToken
        isSeekInFlight = true
        let wasPlaying = isPlaying || (avPlayer?.rate ?? 0) > 0
        pendingSeekWasPlaying = wasPlaying
        AppLog.log(
            "Seek requested (in place): \(String(format: "%.2f", target))s token=\(token) "
                + "from \(String(format: "%.2f", avPlayer?.currentTime().seconds ?? -1))s "
                + "wasPlaying=\(wasPlaying)"
        )
        // A seek issued while the player is actively decoding can be acknowledged
        // (`completed == true`, clock moved) while the audio pipeline keeps playing
        // from where it was, so the decoder is flushed first.
        avPlayer?.pause()
        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        avPlayer?.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [weak self] finished in
            Task { @MainActor in
                self?.finishSeeking(
                    token: token,
                    completed: finished,
                    resumePlayback: wasPlaying
                )
            }
        }
        // AVPlayer does not always invoke a seek's completion block: a second seek
        // can supersede the first, and the handler that never ran left both
        // `isSeekInFlight` and the preview set. The watchdog is the only thing that
        // guarantees the flags come back down.
        armSeekWatchdog(token: token)
    }

    /// Drops every trace of a seek: in-flight flag, watchdog and system target.
    ///
    /// Called whenever the current position stops meaning anything — a song
    /// change, a repeat-one restart, the app coming back to the foreground.
    private func resetSeekState() {
        seekWatchdog?.cancel()
        seekWatchdog = nil
        isSeekInFlight = false
        seekTarget = nil
        nearEndTickCount = 0
        // Bumping the token invalidates a completion that is still in flight, so
        // it cannot resettle the position of the song that replaced it.
        seekToken += 1
    }

    /// Force-finishes a seek whose completion never arrived.
    private func armSeekWatchdog(token: Int) {
        seekWatchdog?.cancel()
        seekWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.isSeekInFlight, token == self.seekToken else {
                return
            }
            AppLog.log("Seek watchdog fired for token=\(token)")
            // The seek paused the player, so a completion that never arrives would
            // otherwise leave the song silent for good.
            self.finishSeeking(
                token: token,
                resumePlayback: self.pendingSeekWasPlaying,
                fromWatchdog: true
            )
        }
    }

    /// Takes the position the player actually landed on once a seek is done, so
    /// the readout and the highlighted lyric line describe the audio rather than
    /// the position that was asked for.
    ///
    /// `fromWatchdog` means the completion never arrived, so the player may still
    /// be reporting the position it is leaving. Reading that would drag the lyric
    /// line back to where the sound was before the drag; the flags are cleared and
    /// the periodic observer resyncs on its next tick instead.
    ///
    /// `completed` is AVPlayer's own answer to "did the seek finish". A `false`
    /// here means the play head did not actually move, and trusting the clock
    /// afterwards is what leaves the progress bar describing a position the audio
    /// never reached. The gap between request and landing is logged either way: it
    /// is the only evidence available from a user's own log.
    private func finishSeeking(
        token: Int,
        completed: Bool = true,
        resumePlayback: Bool = false,
        fromWatchdog: Bool = false
    ) {
        guard token == seekToken else { return }
        seekWatchdog?.cancel()
        seekWatchdog = nil
        // Released before any other check: a seek whose landed position cannot be
        // read still ends the preview, and every early return below would leave
        // `isPreviewingSeek` stuck and freeze the lyric list on the drop point.
        isPreviewingSeek = false
        isSeekInFlight = false
        // Bumped unconditionally so the list re-centres even when the seek lands
        // inside the line that is already highlighted (and therefore does not
        // change `currentLyricIndex`), which is the common case.
        positionRevision += 1
        guard !fromWatchdog, backend == .avPlayer else {
            resumeIfNeeded(resumePlayback)
            updateNowPlayingElapsed()
            return
        }
        let seconds = avPlayer?.currentTime().seconds ?? currentTime
        guard seconds.isFinite else {
            resumeIfNeeded(resumePlayback)
            updateNowPlayingElapsed()
            return
        }
        let requested = currentTime
        let landed = max(0, seconds)
        let drift = landed - requested
        AppLog.log(
            "Seek landed at \(String(format: "%.2f", landed))s "
                + "(requested \(String(format: "%.2f", requested))s, "
                + "drift \(String(format: "%+.2f", drift))s, "
                + "completed=\(completed), "
                + "itemDuration=\(String(format: "%.2f", avPlayer?.currentItem?.duration.seconds ?? -1))s, "
                + "resume=\(resumePlayback))"
        )
        if !completed, abs(drift) > 1 {
            // The player never moved. Keep the position the user dropped on so the
            // interface does not jump, and let the next seek or the observer
            // correct it; retrying automatically would fight the finger.
            AppLog.log("Seek did not complete; keeping the requested position")
            syncPlaybackAnchor()
            updateLyricIndex()
            resumeIfNeeded(resumePlayback)
            updateNowPlayingElapsed()
            return
        }
        currentTime = landed
        syncPlaybackAnchor()
        updateLyricIndex()
        resumeIfNeeded(resumePlayback)
        updateNowPlayingElapsed()
    }

    /// Restarts audio that was paused by `seek(to:)`.
    ///
    /// The pause exists so the decoder flushes before the new position is applied;
    /// without this the player stayed paused after every scrub on a playing song.
    private func resumeIfNeeded(_ resumePlayback: Bool) {
        guard resumePlayback, backend == .avPlayer, let avPlayer else { return }
        guard avPlayer.timeControlStatus != .playing else { return }
        startPlaybackWithFade()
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

        let lastSongID = UserDefaults.standard.string(forKey: SettingKey.lastSongID.rawValue)
            .flatMap(UUID.init(uuidString:))
        let restoredSong = songs.first { $0.id == lastSongID }
            ?? songs.filter { $0.lastPlayedAt != nil }.max { lhs, rhs in
                (lhs.lastPlayedAt ?? .distantPast) < (rhs.lastPlayedAt ?? .distantPast)
            }
        guard let restoredSong else { return }

        let savedQueue = restoredSongsFromDefaults(key: SettingKey.lastQueueIDs.rawValue)
        let savedSourceQueue = restoredSongsFromDefaults(key: SettingKey.lastSourceQueueIDs.rawValue)
        if savedQueue.contains(where: { $0.id == restoredSong.id }) {
            sourceQueue = savedSourceQueue.isEmpty ? savedQueue : savedSourceQueue
            queue = savedQueue
        } else {
            sourceQueue = songs
            queue = orderedQueue(from: songs, keepingFirst: restoredSong)
        }
        queueRevision += 1
        queueTitle = UserDefaults.standard.string(forKey: SettingKey.lastQueueTitle.rawValue) ?? "播放列表"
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
        resetSeekState()
        switch backend {
        case .avPlayer:
            handleTimeControlStatus(avPlayer?.timeControlStatus ?? .paused, forced: true)
            // The wall-clock extrapolation below drifts across a suspension, so
            // the real position is re-read once the app is active again.
            if let seconds = avPlayer?.currentTime().seconds, seconds.isFinite {
                currentTime = max(0, seconds)
                updateLyricIndex()
                positionRevision += 1
            }
        case .systemPlayer:
            isPlaying = systemPlayer.playbackState == .playing
            isBuffering = false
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
            UserDefaults.standard.set(song.id.uuidString, forKey: SettingKey.lastSongID.rawValue)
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
            UserDefaults.standard.removeObject(forKey: SettingKey.lastSongID.rawValue)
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
        // A preparation started for the previous song no longer applies.
        isPreparingMedia = false
        // The now-playing payload looks the cover up synchronously and cannot wait
        // for a decode, so anything not already cached is decoded now — while the
        // song is starting — and the payload is rebuilt when it lands.
        if ArtworkImageCache.shared.image(for: song) == nil {
            warmArtwork(for: song)
        }
        // Always the position the caller asked for. An earlier version resumed
        // from the song's stored `lastPosition` here, and that was a mistake: a
        // stale or wrong stored value made the song open tens of seconds in, while
        // the player's own clock could disagree with it — the lyrics then followed
        // the stored number and the audio played somewhere else entirely. Starting
        // where the caller says is the only predictable behaviour.
        currentTime = min(max(0, startAt), max(duration - 0.1, 0))
        AppLog.log(
            "Playback starts at \(String(format: "%.2f", currentTime))s of \(String(format: "%.2f", duration))s"
        )
        syncPlaybackAnchor()
        // Lyrics of the previous song would otherwise be matched against this
        // song's position until the new document loads.
        lyricsDocument = .empty
        lyricsState = .loading
        currentLyricIndex = nil
        // A seek belonging to the previous song must not bleed into this one.
        isPreviewingSeek = false
        seekTarget = nil
        resetSeekState()
        // The line context of the new song is new even when its index happens to
        // be the same number as the old one's.
        positionRevision += 1

        if song.source == .imported, let url = song.localURL {
            // A sandbox file is a real file URL, and seeking in one is reliable.
            prepareAVPlayer(url: url, song: song, startAt: currentTime, autoplay: autoplay)
        } else if let id = song.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id),
                  let assetURL = item.assetURL {
            if Self.usesMediaCache {
                // Export first, then play the local copy: exact seeking, at the
                // cost of a few seconds before the first sound.
                beginMediaLibraryPlayback(song: song, item: item, autoplay: autoplay)
            } else {
                // Play the library item directly. This is only acceptable because
                // `prepareAVPlayer` now asks for precise timing on the asset; with
                // approximate timing this path could not seek at all.
                prepareAVPlayer(
                    url: assetURL,
                    song: song,
                    startAt: currentTime,
                    autoplay: autoplay
                )
            }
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

        // Nothing resumes from a stored position any more, so the field is zeroed
        // as the song starts. It used to hold a stale value that playback then
        // trusted, which is what made a song open part-way through.
        clearStoredPosition(for: song)

        UserDefaults.standard.set(song.id.uuidString, forKey: SettingKey.lastSongID.rawValue)
        library.verifyTagsForPlayingSong(song)
        library.preloadArtwork(for: song)
        updateLyricIndex()
        updateNowPlaying()

        // Warm the next song's local copy while this one plays, so switching to it
        // does not show the preparation step.
        prefetchUpcomingMedia()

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
        // Precise timing, not approximate.
        //
        // `AVURLAssetPreferPreciseDurationAndTimingKey` is what makes random access
        // by time exact. Apple's documentation is explicit that without it «AVPlayer
        // supports approximate random access by time when full precision isn't
        // available», and that container formats other than QuickTime and MPEG-4
        // «don't provide sufficient summary information» for the system to compute
        // accurate timing without examining the content. FLAC is such a format: a
        // seek was therefore answered approximately — the clock moved to the
        // requested time while the decoder stayed near where it was, which is
        // exactly the "lyrics ahead of the sound" and "same spot, different audio"
        // reports. The flag makes AVFoundation parse enough of the stream to seek
        // precisely.
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let item = AVPlayerItem(asset: asset)
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.handleAVPlayerItemStatus(item, autoplay: autoplay)
            }
        }
        let player = AVPlayer(playerItem: item)
        // Keeps the output quiet, so a new track can fade in instead of starting
        // with a click on the very first sample.
        player.volume = 1
        timeControlObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            Task { @MainActor in
                self?.handleTimeControlStatus(player.timeControlStatus)
            }
        }
        player.actionAtItemEnd = .pause
        avPlayer = player
        backend = .avPlayer
        currentMediaURL = url
        duration = max(song.duration, 0)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            // The callback hops to the main actor through a `Task`, so it can run
            // after the player it came from has been torn down and replaced. The
            // item identity is captured here and re-checked there: without it a
            // late tick from the previous song wrote its position into the new
            // one, which moved the progress bar (and the lyrics) somewhere the
            // current audio had never been.
            let observedItem = item
            Task { @MainActor [weak self] in
                guard let self, self.avPlayer?.currentItem === observedItem else { return }
                self.handleAVTimeUpdate(time)
            }
        }

        // Playback must not start until the initial seek has landed.
        //
        // Nothing is seeked or played here. The item is still `.unknown` at this
        // point, and both a seek and a `rate` change issued now are discarded; the
        // position is applied from `handleAVPlayerItemStatus` once the item reports
        // `.readyToPlay`.
        pendingStartAt = startAt
        pendingAutoplay = autoplay
        if !autoplay {
            isPlaying = false
        }
    }

    /// Applies the requested start position once the item can accept it.
    ///
    /// A seek before `.readyToPlay` is dropped, which is why the interface could
    /// show a position the audio never reached. The seek is therefore issued here,
    /// and playback starts only after it reports completion — setting `rate` while
    /// a seek is in flight cancels that seek, which produced the same symptom from
    /// the other direction.
    private func applyPendingStartPosition(for item: AVPlayerItem, autoplay: Bool) {
        let startAt = pendingStartAt
        let shouldPlay = autoplay || pendingAutoplay
        guard startAt > 0.25 else {
            if shouldPlay {
                beginPlaybackAfterPrepare()
            } else {
                isPlaying = false
                isRebuildingForSeek = false
            }
            return
        }

        let tolerance = CMTime(seconds: 0.25, preferredTimescale: 600)
        AppLog.log(
            "Applying start position \(String(format: "%.2f", startAt))s "
                + "(item ready, autoplay=\(shouldPlay))"
        )
        item.seek(
            to: CMTime(seconds: startAt, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        ) { [weak self] finished in
            Task { @MainActor in
                let landed = item.currentTime().seconds
                AppLog.log(
                    "Start position applied at \(String(format: "%.2f", landed))s "
                        + "(requested \(String(format: "%.2f", startAt))s, completed=\(finished))"
                )
                guard let self else { return }
                self.currentTime = landed.isFinite ? max(0, landed) : startAt
                self.syncPlaybackAnchor()
                self.updateLyricIndex()
                guard shouldPlay else {
                    self.isPlaying = false
                    self.isRebuildingForSeek = false
                    return
                }
                self.beginPlaybackAfterPrepare()
            }
        }
    }

    /// Activates the session and starts the audio, after any initial seek landed.
    private func beginPlaybackAfterPrepare() {
        defer { isRebuildingForSeek = false }
        do {
            try activateAudioSession()
            startPlaybackWithFade()
        } catch {
            isPlaying = false
            AppLog.log("AVPlayer start failed: \(error.localizedDescription)")
            library.errorPresentation = AppErrorPresentation(
                title: "播放失败",
                message: error.localizedDescription
            )
        }
    }

    /// Plays a media-library song from its local copy, exporting one if needed.
    ///
    /// The previous backend is stopped first, so the previous song does not keep
    /// playing under the "preparing" indicator. If the export fails — a protected
    /// item, or one that is still only in iCloud — playback falls back to the
    /// `ipod-library://` URL, which at least produces sound even though seeking it
    /// is unreliable.
    private func beginMediaLibraryPlayback(
        song: Song,
        item: MPMediaItem,
        autoplay: Bool
    ) {
        guard let assetURL = item.assetURL else {
            isPlaying = false
            library.errorPresentation = AppErrorPresentation(
                title: "无法播放",
                message: "这首歌受版权保护或尚未下载到本机。"
            )
            return
        }
        let songID = song.id
        let startAt = currentTime
        teardownCurrentBackend()
        isPlaying = false
        isPreparingMedia = true
        AppLog.log("Media cache: preparing \(song.title)")

        Task { @MainActor [weak self] in
            let localURL = await MediaCacheService.shared.localURL(
                for: songID,
                assetURL: assetURL
            )
            guard let self else { return }
            // The user may have moved on while the export ran.
            guard self.currentSong?.id == songID else {
                AppLog.log("Media cache: prepared copy discarded, song changed")
                return
            }
            self.isPreparingMedia = false
            if let localURL {
                AppLog.log("Media cache: playing local copy")
                self.prepareAVPlayer(
                    url: localURL,
                    song: song,
                    startAt: startAt,
                    autoplay: autoplay
                )
            } else {
                AppLog.log("Media cache: export failed, streaming the library item")
                self.prepareAVPlayer(
                    url: assetURL,
                    song: song,
                    startAt: startAt,
                    autoplay: autoplay
                )
            }
            self.prefetchUpcomingMedia()
        }
    }

    /// Decodes the cover ahead of the now-playing payload needing it.
    ///
    /// `NowPlayingService` cannot wait for a decode, so it publishes the payload
    /// without artwork and fills it in later. Pre-warming the cache during the
    /// export window means the first payload already has it.
    private func warmArtwork(for song: Song) {
        let songID = song.id
        let artworkKey = song.artworkCacheKey
        let artworkData = song.artworkData
        let mediaLibraryID = song.mediaLibraryID
        Task { @MainActor [weak self] in
            guard let image = await ArtworkImageCache.shared.decodedArtwork(
                artworkData: artworkData,
                mediaLibraryID: mediaLibraryID,
                maxSide: 900
            ) else { return }
            ArtworkImageCache.shared.store(
                image,
                songID: songID,
                artworkKey: artworkKey,
                maxSide: 900
            )
            guard let self, self.currentSong?.id == songID else { return }
            // Straight onto the published payload: `updateNowPlaying()` would be
            // rejected by its signature cache, which does not include artwork.
            self.nowPlayingService.rebuildWithArtworkIfCurrent(
                songID: songID,
                artworkKey: artworkKey,
                image: image
            )
        }
    }

    /// Exports the next song in the background so switching to it is instant.
    ///
    /// The export is the only visible delay in the media-cache design; doing it
    /// while the current song plays hides it almost entirely.
    private func prefetchUpcomingMedia() {
        // Do not compete with an export that is already running: two concurrent
        // transcodes would slow the song the user is actually waiting for.
        guard !isPreparingMedia else { return }
        // Two songs deep: with a four-second export and songs that last minutes,
        // one track of look-ahead is enough in steady state, but skipping ahead
        // one extra track then costs nothing.
        for next in upcomingQueue.prefix(2)
        where next.source == .mediaLibrary {
            guard let id = next.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id),
                  let assetURL = item.assetURL else {
                continue
            }
            let songID = next.id
            Task.detached(priority: .utility) { [songID] in
                _ = await MediaCacheService.shared.localURL(
                    for: songID,
                    assetURL: assetURL
                )
            }
        }
    }

    /// Starts (or restarts) the audio with a short fade-in.
    ///
    /// `play()` begins at full volume on the first sample of whatever the decoder
    /// produces, which is audible as a faint click on loud masters and after a
    /// pause; a short ramp removes it without making the start feel slow.
    /// `AVPlayer.volume` has no fade-aware setter, so the ramp is stepped.
    private func startPlaybackWithFade() {
        guard let avPlayer else { return }
        let target = Float(rate)
        avPlayer.volume = 0
        avPlayer.rate = target
        let steps = 6
        for step in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015 * Double(step)) { [weak avPlayer] in
                avPlayer?.volume = Float(step) / Float(steps)
            }
        }
        isPlaying = true
        isBuffering = avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
        syncPlaybackAnchor()
    }

    /// Single source of truth for `isPlaying` on the AVPlayer path.
    ///
    /// The flag used to be assigned by hand in four places as well as from this
    /// observer, so a stalled buffer could leave the interface claiming a song
    /// was playing. `timeControlStatus` is the player's own answer.
    private func handleTimeControlStatus(
        _ status: AVPlayer.TimeControlStatus,
        forced: Bool = false
    ) {
        switch status {
        case .playing:
            isBuffering = false
            if !isPlaying || forced {
                isPlaying = true
                syncPlaybackAnchor()
                updateNowPlaying()
            } else {
                syncPlaybackAnchor()
            }
        case .waitingToPlayAtSpecifiedRate:
            // Still "playing" as far as the user is concerned, but no sound yet.
            isBuffering = true
            if !isPlaying {
                isPlaying = true
                updateNowPlaying()
            }
        case .paused:
            isBuffering = false
            guard isPlaying || forced else { return }
            isPlaying = false
            playbackAnchorDate = nil
            updateNowPlaying()
        @unknown default:
            break
        }
    }

    private func prepareSystemPlayer(
        around song: Song,
        item: MPMediaItem,
        startAt: TimeInterval,
        autoplay: Bool
    ) {
        AppLog.log("Preparing system player: mediaID=\(item.persistentID)")
        // The system queue is kept: `stop()` drops it, and a queue change issued in
        // the same run loop right after a `stop()` is discarded — the player then
        // keeps playing the previous track while `nowPlayingItem` keeps reporting
        // it, so every song change snapped back to the same one.
        teardownCurrentBackend(keepingSystemQueue: true)
        backend = .systemPlayer

        let queueIDs = Set(queue.compactMap(\.mediaLibraryID))
        let resolved = MediaLibraryService.mediaItems(withPersistentIDs: Array(queueIDs))
        let orderedItems = queue.compactMap { queuedSong -> MPMediaItem? in
            guard let id = queuedSong.mediaLibraryID else { return nil }
            return resolved[id]
        }
        let collectionItems = orderedItems.isEmpty ? [item] : orderedItems
        let startTime = max(0, startAt)

        // A queue *descriptor*, not a bare collection.
        //
        // `MPMusicPlayerMediaItemQueueDescriptor` is the documented way to say both
        // "these are the items" and "play this one first, from this many seconds
        // in". The previous code built a collection and then assigned
        // `nowPlayingItem` afterwards; that assignment is not how the starting item
        // is chosen, so the player kept playing whatever was current while the app
        // drew the newly selected song's lyrics.
        let descriptor = MPMusicPlayerMediaItemQueueDescriptor(
            itemCollection: MPMediaItemCollection(items: collectionItems)
        )
        descriptor.startItem = item
        if startTime > 0.25 {
            descriptor.setStartTime(startTime, for: item)
        }

        systemPlayer.setQueue(with: descriptor)
        systemQueueIDs = collectionItems.map(\.persistentID)
        systemPlayer.prepareToPlay()

        // The player reports its previous item for a moment after a programmatic
        // change. Ignoring those reports stops `syncSystemNowPlayingItem` from
        // dragging `currentSong` back to the song it is leaving.
        systemSwitchGuardUntil = ProcessInfo.processInfo.systemUptime + 2.5
        AppLog.log(
            "System queue set: items=\(collectionItems.count) "
                + "startItem=\(item.persistentID) "
                + "startAt=\(String(format: "%.2f", startTime))s "
                + "nowPlaying=\(systemPlayer.nowPlayingItem?.persistentID ?? 0)"
        )

        if autoplay {
            do {
                try activateAudioSession()
                systemPlayer.play()
                isPlaying = true
                isBuffering = systemPlayer.playbackState == .stopped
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
        verifySystemPlayerSwitched(to: item, startAt: startTime, autoplay: autoplay)
    }

    /// Checks that the system player really switched to the requested item.
    ///
    /// `MPMusicPlayerController.setQueue` is asynchronous and can be dropped
    /// entirely (for example when another queue change is still settling). When
    /// that happens the player keeps its previous track and the whole app follows
    /// it. Detecting it here lets the AVPlayer path take over instead of leaving
    /// the user stuck on one song.
    private func verifySystemPlayerSwitched(
        to item: MPMediaItem,
        startAt: TimeInterval,
        autoplay: Bool
    ) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.backend == .systemPlayer else { return }
            let current = self.systemPlayer.nowPlayingItem?.persistentID
            guard current != item.persistentID else { return }
            AppLog.log(
                "System player did not switch (wanted \(item.persistentID), got \(current ?? 0)); "
                    + "falling back to AVPlayer"
            )
            guard let song = self.currentSong,
                  song.source == .mediaLibrary,
                  let assetURL = item.assetURL else {
                self.library.errorPresentation = AppErrorPresentation(
                    title: "无法播放",
                    message: "这首歌无法在当前设备上定位，可能受版权保护或未下载。"
                )
                return
            }
            self.prepareAVPlayer(
                url: assetURL,
                song: song,
                startAt: startAt,
                autoplay: autoplay
            )
        }
    }

    private func teardownCurrentBackend(keepingSystemQueue: Bool = false) {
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
        if !keepingSystemQueue {
            systemPlayer.stop()
            // `stop()` drops the system queue, so the remembered ids no longer
            // describe what the player holds.
            systemQueueIDs = []
        }
        backend = .none
    }

    private func handleAVPlayerItemStatus(_ item: AVPlayerItem, autoplay: Bool) {
        switch item.status {
        case .readyToPlay:
            AppLog.log(
                "AVPlayerItem ready (pendingStartAt=\(String(format: "%.2f", pendingStartAt))s, "
                    + "autoplay=\(autoplay))"
            )
            // The initial position can only be applied now.
            //
            // `AVPlayerItem` is `.unknown` for a moment after it is created, and a
            // seek requested before `.readyToPlay` is silently dropped — while the
            // player's clock still reports the requested time. That is the whole
            // "progress bar at 2:13, sound at 0:00" failure: the interface showed a
            // seek that the decoder never performed. Every position change is
            // issued from here, after the item is ready.
            applyPendingStartPosition(for: item, autoplay: autoplay)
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

        healStuckPreviewIfNeeded(reported: seconds)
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

    /// Last resort for a preview flag that outlived its gesture.
    ///
    /// While scrubbing, `currentTime` is the finger's position and the audio keeps
    /// playing underneath, so the reported position and the previewed one drift
    /// apart — by design, and only until the finger lifts. Once they differ by
    /// several seconds with no seek in flight and no system-player target, no
    /// gesture can explain it any more: the preview is stale and the audio
    /// position wins. This keeps a lost touch-up from leaving the lyrics frozen
    /// for the rest of the song.
    private func healStuckPreviewIfNeeded(reported: TimeInterval) {
        guard isPreviewingSeek, !isSeekInFlight, seekTarget == nil else { return }
        guard reported.isFinite else { return }
        guard abs(reported - currentTime) > 3 else { return }
        AppLog.log(
            "Stuck seek preview cleared: preview=\(String(format: "%.2f", currentTime)) audio=\(String(format: "%.2f", reported))"
        )
        isPreviewingSeek = false
        positionRevision += 1
    }

    private func startSystemTimer() {
        systemTimer?.invalidate()
        // 0.2 s, matching the AVPlayer observer. At 0.5 s the highlighted line
        // changed up to half a second after the singing did, which read as the
        // lyrics lagging behind.
        systemTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handleSystemTimeUpdate()
            }
        }
        systemTimer?.tolerance = 0.05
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
        } else if seekTarget != nil,
                  ProcessInfo.processInfo.systemUptime - systemSeekStartedAt > 2.5 {
            // The player never moved. Drop the preview so the highlight follows the
            // audio again instead of sitting on the drop point forever.
            AppLog.log(
                "System seek ignored (target \(String(format: "%.2f", seekTarget ?? -1))s, "
                    + "still at \(String(format: "%.2f", time))s); resyncing"
            )
            seekTarget = nil
            isPreviewingSeek = false
            positionRevision += 1
        }
        if !isPreviewingSeek, time.isFinite, time >= 0 {
            currentTime = time
        }
        isPlaying = systemPlayer.playbackState == .playing
        isBuffering = false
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
        checkSystemPlaybackEnd(at: time)
    }

    private func syncSystemNowPlayingItem(_ item: MPMediaItem) {
        // Ignore the previous track that the player reports while a programmatic
        // switch is still settling.
        guard ProcessInfo.processInfo.systemUptime >= systemSwitchGuardUntil else { return }
        let id = String(item.persistentID)
        guard let index = queue.firstIndex(where: { $0.mediaLibraryID == id }),
              currentIndex != index else {
            return
        }
        // The song the system moved away from is no longer resumed from a stored
        // position, so nothing is saved here; the new song simply starts at zero.
        currentIndex = index
        currentSong = queue[index]
        duration = max(queue[index].duration, 0)
        currentTime = 0
        syncPlaybackAnchor()
        updateLyricIndex()
        positionRevision += 1
        Task {
            await loadLyrics(for: queue[index])
        }
    }

    /// The system player advances the queue on its own, so the end of a song has
    /// to be observed rather than requested.
    ///
    /// Without this, "列表循环" and "单曲循环" never applied to media-library songs:
    /// the system queue simply ran out and playback stopped.
    private func checkSystemPlaybackEnd(at time: TimeInterval) {
        guard let song = currentSong, duration > 0 else { return }
        guard time.isFinite, time >= duration - 0.6 else { return }
        guard systemPlayer.playbackState == .playing else { return }
        switch repeatMode {
        case .off:
            return
        case .one:
            library.updatePlaybackState(for: song, completed: true)
            systemPlayer.currentPlaybackTime = 0
            currentTime = 0
            syncPlaybackAnchor()
            updateLyricIndex()
            positionRevision += 1
        case .all:
            library.updatePlaybackState(for: song, completed: true)
        }
    }

    /// Advances only after the end has been seen on two consecutive ticks.
    ///
    /// One sample was not enough. A seek that only moved the player's clock — the
    /// failure behind "the bar reached the end while the sound was still at the
    /// start" — produced exactly one sample at `duration`, and the queue advanced
    /// on it, skipping the rest of the song. Two consecutive observations cost a
    /// fifth of a second at a real ending and cannot be produced by a single jump.
    private func checkPlaybackEnd(at time: TimeInterval) {
        guard duration > 0, time >= duration - 0.22 else {
            nearEndTickCount = 0
            return
        }
        nearEndTickCount += 1
        guard nearEndTickCount >= 2 else { return }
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
                    self.startPlaybackWithFade()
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
        resetSeekState()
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
        UserDefaults.standard.set(queueTitle, forKey: SettingKey.lastQueueTitle.rawValue)
        UserDefaults.standard.set(queue.map { $0.id.uuidString }, forKey: SettingKey.lastQueueIDs.rawValue)
        UserDefaults.standard.set(sourceQueue.map { $0.id.uuidString }, forKey: SettingKey.lastSourceQueueIDs.rawValue)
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
        // `stableLineIndex` rather than the binary-search `lineIndex`: karaoke LRC
        // can put two lines on the same timestamp, and a positional lookup then
        // highlighted the wrong one — which is what made the lyrics drift from the
        // audio after every drag.
        let nextIndex = lyricsDocument.stableLineIndex(at: currentTime)
        guard nextIndex != currentLyricIndex else { return }
        let previous = currentLyricIndex
        currentLyricIndex = nextIndex
        // Logged on every line change: it is a few dozen lines per song, and it is
        // the only way to tell from an exported log whether the highlight followed
        // the audio or the list failed to follow the highlight.
        let text = nextIndex.flatMap { index -> String? in
            lyricsDocument.lines.indices.contains(index)
                ? String(lyricsDocument.lines[index].text.prefix(24))
                : nil
        } ?? "-"
        let previousText = previous.map { "\($0)" } ?? "nil"
        let nextText = nextIndex.map { "\($0)" } ?? "nil"
        AppLog.log(
            "Lyric \(previousText)→\(nextText) at \(String(format: "%.2f", currentTime))s [\(text)]"
        )
        updateNowPlaying()
    }

    private func syncPlaybackAnchor(at date: Date = Date()) {
        playbackAnchorTime = currentTime
        playbackAnchorDate = date
    }

    private func loadLyrics(for song: Song) async {
        // The model is only read here, on the main actor. Everything after the
        // first `await` compares and uses these values: a `@Model` that SwiftData
        // invalidated mid-load (a save from the tag sweep, a background merge)
        // would fault on the next property access.
        let songID = song.id
        let songDuration = song.duration
        let document = await lyricsService.lyrics(for: song)
        guard currentSong?.id == songID else { return }
        let offset = storedLyricsOffset(for: songID)
        lyricsOffset = offset
        var resolved = shiftedDocument(document, by: offset)
        // Most LRC files only stamp whole lines. When the audio file also carries
        // word-level timing, prefer that version so the karaoke highlight follows
        // the singing instead of spreading one line's time evenly across its
        // characters. Only words are taken from it; the line texts, translations
        // and offset of the document above stay as they are.
        if let timed = await wordTimedLyrics(forSongID: songID),
           currentSong?.id == songID {
            let timedDocument = shiftedDocument(
                LyricsParser.parse(timed, duration: songDuration),
                by: offset
            )
            resolved = LyricsDocument(
                metadata: resolved.metadata,
                lines: LyricsParser.adoptingWordTimings(from: timedDocument, into: resolved.lines)
            )
        }
        guard currentSong?.id == songID else { return }
        lyricsDocument = resolved
        lyricsState = resolved.lines.isEmpty ? .unavailable : .available
        updateLyricIndex()
        updateNowPlaying()
    }

    /// Asks the lyrics service for an instrumented copy without holding the model
    /// across the `await`: the service needs the model only to find the file, and
    /// it does that before suspending.
    private func wordTimedLyrics(forSongID songID: UUID) async -> String? {
        guard let song = currentSong, song.id == songID else { return nil }
        return await lyricsService.wordTimedLyricsIfAvailable(for: song)
    }

    private func storedLyricsOffset(for songID: UUID) -> TimeInterval {
        UserDefaults.standard.double(forKey: SettingKey.lyricsOffset(songID: songID))
    }

    /// Applies the user's lyric offset.
    ///
    /// The shifted document is re-sorted by `(startTime, sourceOrder)` afterwards.
    /// Clamping at zero for a negative offset collapses every leading line onto
    /// `0`, so the list is no longer strictly increasing, and every positional
    /// lookup through it was then free to pick the wrong line.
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
        return LyricsDocument(
            metadata: document.metadata,
            lines: Self.sortedLines(lines)
        )
    }

    /// Total order on start time, then on the line's order in the file.
    ///
    /// Shared with the parser so a document is ordered the same way however it was
    /// produced. Equal start times are common in karaoke LRC, so the second key is
    /// what keeps the order deterministic.
    static func sortedLines(_ lines: [LyricLine]) -> [LyricLine] {
        lines.sorted { lhs, rhs in
            if abs(lhs.startTime - rhs.startTime) > 0.001 {
                return lhs.startTime < rhs.startTime
            }
            return lhs.sourceOrder < rhs.sourceOrder
        }
    }

    private func markCurrentSongPlayed() {
        guard let song = currentSong else { return }
        library.markPlayed(song)
    }

    /// Clears this song's stored resume position.
    ///
    /// The library still records `lastPosition` (it is part of the persisted
    /// model), but playback no longer resumes from it: a stored position that had
    /// drifted from the player's real clock was what made songs open part-way
    /// through. Nothing reads it, so it is actively zeroed on a song switch and on
    /// completion to keep the database honest.
    private func clearStoredPosition(for song: Song) {
        guard song.lastPosition != 0 else { return }
        song.lastPosition = 0
    }

    /// Playback rate published to the lock screen: zero while paused, so the
    /// system's progress bar does not keep advancing.
    private var nowPlayingRate: Float {
        isPlaying ? Float(rate) : 0
    }

    /// Whether media-library songs are copied to a local file before playing.
    ///
    /// `false` now that the player requests precise timing on the asset, which is
    /// the documented control for exact time-based random access and removes the
    /// reason the copy existed. The copy path is kept intact: if precise-timing
    /// seeking turns out to be inexact on a given device or file, flipping this to
    /// `true` restores the behaviour that was already verified to be exact, with no
    /// other change.
    private static let usesMediaCache = false

    private func updateNowPlaying() {
        guard let song = currentSong else {
            nowPlayingService.clear()
            return
        }
        nowPlayingService.update(
            song: song,
            elapsed: currentTime,
            duration: duration,
            rate: nowPlayingRate,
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
        // Rebuilt once per document rather than on every payload call: the string
        // is a few hundred lines long and the payload is compared against its
        // signature on every tick.
        if let cachedSystemLyrics,
           cachedSystemLyrics.songID == song.id,
           cachedSystemLyrics.document == lyricsDocument {
            return cachedSystemLyrics.text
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
        let text = lines.isEmpty ? nil : lines.joined(separator: "\n")
        cachedSystemLyrics = CachedSystemLyrics(
            songID: song.id,
            document: lyricsDocument,
            text: text
        )
        return text
    }

    private struct CachedSystemLyrics {
        var songID: UUID
        var document: LyricsDocument
        var text: String?
    }

    private func updateNowPlayingElapsed() {
        nowPlayingService.updateElapsed(currentTime, rate: nowPlayingRate)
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
