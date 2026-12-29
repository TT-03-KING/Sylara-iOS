import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit
import WidgetKit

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
    /// Which song `lyricsDocument` belongs to. Every load clears it and every
    /// finished load stamps it, so the interface can verify the document it is
    /// about to show really is the playing song's — without this check, a slow
    /// lyric load (or any path that swapped songs without a full lyric reset)
    /// let the previous song's line keep showing under the new song's cover.
    private(set) var lyricsSongID: UUID?
    /// The song whose lyrics are being fetched right now, if any.
    ///
    /// `lyricsSongID` only changes when a load *finishes*, so it cannot answer
    /// "is one already running?". Without this the per-tick ownership check
    /// below would start a fresh fetch every 0.2 s for the whole duration of the
    /// first one.
    @ObservationIgnored private var lyricsLoadSongID: UUID?
    private(set) var lyricsOffset: TimeInterval = 0
    /// Advances every time the position the audio is *actually* at changes on its
    /// own: a seek the player performed, not one the user is dragging towards.
    ///
    /// Views that follow playback (the lyric list) watch this instead of
    /// `currentLyricIndex`: a seek can land inside the line that is already
    /// highlighted, in which case the index never changes, and nothing that only
    /// listens to the index would bring the list back to the playing line.
    private(set) var positionRevision = 0

    /// The songs still to come, in play order, with the current song excluded,
    /// each carrying its index inside `queue`.
    ///
    /// In list repeat the queue is a cycle, so the part that already played
    /// comes round again. It is therefore appended *after* the upcoming part
    /// instead of being left where it is — before the current song, where the
    /// queue panel cannot show it, and where, at the last song, the panel would
    /// claim "已是最后一首" while the next song is the first one.
    ///
    /// The order is the queue's own, in every mode: 随机 shuffles once when the
    /// queue is built and then walks that order, so both modes have a real
    /// answer to "what plays next" and the cycle can be shown truthfully.
    var upcomingEntries: [QueueEntry] {
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            return queue.enumerated().map { QueueEntry(index: $0.offset, song: $0.element) }
        }
        // 单曲循环: the queue is not advancing at all, so there is genuinely
        // nothing next. Listing the following tracks there read as "these will
        // play soon", which is the opposite of what the mode does.
        if repeatMode == .one { return [] }
        let upcoming = ((currentIndex + 1)..<queue.count).map {
            QueueEntry(index: $0, song: queue[$0])
        }
        guard repeatMode == .all else { return upcoming }
        let played = (0..<currentIndex).map { QueueEntry(index: $0, song: queue[$0]) }
        return upcoming + played
    }

    var playbackMode: PlaybackMode {
        didSet {
            UserDefaults.standard.set(playbackMode.rawValue, forKey: SettingKey.playbackMode.rawValue)
            rebuildQueue(keepingCurrentSong: true)
            startHeartFeelTopUpIfNeeded()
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
    /// Resolves stream URLs for songs that live on an online provider. Never
    /// asked to do anything unless the current song's source is `.online`.
    @ObservationIgnored private let onlineService: OnlineMusicService
    /// Read live for the crossfade preference; never cached, so flipping the
    /// setting takes effect on the very next track switch.
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let nowPlayingService = NowPlayingService()
    /// Identifies the latest system-player switch request.
    @ObservationIgnored private var systemSwitchToken = 0
    /// Fails a buffer that never resolves, instead of waiting forever.
    @ObservationIgnored private var bufferWatchdog: Task<Void, Never>?
    /// Collapses the several timer ticks that all see "the song ended".
    @ObservationIgnored private var lastSystemEndHandled: (songID: UUID, at: Date)?
    @ObservationIgnored private var avPlayer: AVPlayer?
    /// 本首歌已经提前交叉切换过一次。防止淡出窗口内的多个 tick 重复触发切歌，
    /// 也防止往回 seek 后又重复触发——重新进入窗口前它会被复位。
    @ObservationIgnored private var crossfadeTriggered = false
    /// 当前歌曲与下一首算好的 AutoMix 计划（nil = 无可用计划/关闭）。
    @ObservationIgnored private var autoMixPlan: AutoMixPlan?
    /// 正在播放切歌那一次过渡使用的计划；旧曲淡出与新曲淡入共用。
    @ObservationIgnored private var transitionPlan: AutoMixPlan?
    @ObservationIgnored private var autoMixTask: Task<Void, Never>?
    /// 自动切歌时新曲要跳过的开头时长；手动切歌保持 nil。
    @ObservationIgnored private var pendingAutoMixStartOffset: TimeInterval?
    /// 本次 playCurrent 是否由 AutoMix 自动切歌触发（决定是否沿用 transitionPlan）。
    @ObservationIgnored private var pendingAutoMixTransition = false
    /// 锁屏动态封面的预取任务；播放页只复用同一份本地缓存。
    @ObservationIgnored private var motionCoverTask: Task<Void, Never>?
    /// 心动模式的在途补队列任务与"这首歌已经补过"的标记。
    @ObservationIgnored private var heartFeelTask: Task<Void, Never>?
    @ObservationIgnored private var heartFeelSeededFor: UUID?
    /// 小组件快照的去重键：歌、状态、队列、下一首都没变就不重写。
    @ObservationIgnored private var lastWidgetKey = ""
    /// App Group 解析结果每次启动只打一条，导出日志里能看出签名给了哪些 group。
    @ObservationIgnored private var didLogWidgetGroup = false
    /// 在途的封面导出任务（写进 App Group 给小组件用）。
    @ObservationIgnored private var widgetArtworkTask: Task<Void, Never>?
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
    /// 当前在线流的地址与 asset 是否开了精确 timing。起播用普通 asset 保证速度，
    /// 第一次拖动时再用精确 asset 重建，代价只落在 seek 那一刻。
    /// 缓冲超时降档只重试一次，避免慢网下无限换 URL。
    @ObservationIgnored private var onlineQualityRetryCount = 0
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
    /// True from the first change event of a progress-bar drag until the drop is
    /// committed or abandoned.
    ///
    /// While the finger is down the audio keeps playing under the preview, so the
    /// periodic observer reports a position several seconds away from the one on
    /// screen. That is the gesture working as intended, not a preview that
    /// outlived its touch-up, and it must not be "healed" back to the audio
    /// position: doing so made the bar jump between the drop point and the
    /// playing position for as long as the finger stayed down.
    @ObservationIgnored private var isScrubGestureActive = false
    /// When `previewSeek` last ran, so a gesture whose touch-up never arrives can
    /// still be expired.
    @ObservationIgnored private var lastPreviewActivity: TimeInterval = 0
    /// A preview that has not moved for this long is treated as abandoned.
    private static let scrubGestureIdleLimit: TimeInterval = 20
    /// True while the player is waiting for its buffer instead of producing
    /// sound. Kept apart from `isPlaying` so the interface can say "缓冲中"
    /// rather than claiming a paused song is playing.
    private(set) var isBuffering = false
    /// True when the current online song is playing a trial clip rather than the
    /// whole track.
    ///
    /// Separate from `isBuffering` and from every error path because it is not a
    /// failure: something *is* playing, just not all of it. The interface needs
    /// to be able to say so, and the next attempt — after the user fixes the
    /// entitlement account — must be able to clear it.
    private(set) var isPreviewOnly = false
    /// 服务端实际下发的在线音质档（hires / lossless / exhigh / standard / outer），
    /// 供播放页显示音质徽标。本地歌曲为 nil，切歌即重置。
    private(set) var currentStreamQuality: String?
    /// Playback speed the user picked. 1 is normal.
    private(set) var rate: Double = 1.0
    /// Sleep timer, when one is armed.
    private(set) var sleepTimerEndDate: Date?
    /// Set when the sleep timer fires while playing: the current song is allowed
    /// to finish and the pause happens at the next track transition. Cleared by
    /// the track-end handler, by arming a new timer, and by any manual song
    /// choice (which expresses a fresh intent to keep listening).
    private(set) var stopAfterCurrentTrack = false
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
    /// 本次拖动的近似 seek 校正次数（最多 1 次），新拖动开始时清零。
    @ObservationIgnored private var seekCorrections = 0
    /// 当前流的 URL 与 asset 是否带 precise timing（见 `prepareAVPlayer`）。
    @ObservationIgnored private var currentStreamURL: URL?
    @ObservationIgnored private var currentAssetUsesPreciseTiming = false
    /// 后台 precise 重建任务：起播后静默解析远程 FLAC，就绪后无缝接管。
    @ObservationIgnored private var preciseSwapTask: Task<Void, Never>?
    @ObservationIgnored private var preciseSwapToken = 0
    /// 当前解析中的 precise asset 及其 URL（同一首歌只解析一次；重复调度
    /// 复用进行中的任务，绝不从头重启——日志证明重启互相踢掉，解析永远
    /// 跑不完，接管从未发生）。
    @ObservationIgnored private var preciseSwapAsset: AVURLAsset?
    @ObservationIgnored private var preciseSwapURL: URL?
    /// 第二条接管通道：后台整曲下载到本地缓存，完成后用本地 asset（建索引
    /// 瞬时）接管——不依赖 CDN 支持精确解析。谁先就绪谁接管。
    @ObservationIgnored private var streamCacheTask: Task<Void, Never>?
    @ObservationIgnored private var streamCacheURL: URL?
    /// 未挂载到任何 AVPlayer 的 item 不会自行加载媒体数据，status 恒为
    /// `.unknown`——`load(.duration)` 只解析出 duration 这一个属性，媒体
    /// 缓冲要靠播放器驱动（日志(29)(30) 实锤：52MB 已下载到本地的 FLAC 和
    /// 2MB 的 MP3 都 10s not ready）。两个通道的候选 item 先挂到各自的
    /// 临时播放器（rate=0 不出声）驱动加载，ready 后再无缝接管主播放器。
    @ObservationIgnored private var remotePrewarmPlayer: AVPlayer?
    @ObservationIgnored private var cachedPrewarmPlayer: AVPlayer?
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
        /// 自研 FLAC 精确引擎（libFLAC + AVAudioEngine）：seek 采样级精确。
        case flacStream
    }

    /// Identifies the online stream resolution in flight, so a slow answer for a
    /// song the user has already skipped past cannot start playing under the
    /// new song.
    @ObservationIgnored private var onlineResolveToken = 0
    /// FLAC 精确引擎后端（在线 .flac 流）。见 FLACStreamEngine 文档。
    @ObservationIgnored private var flacEngine: FLACStreamEngine?
    /// FLAC 后端的 0.2 s 进度 tick（与 AVPlayer 的 periodic observer 等价）。
    @ObservationIgnored private var flacTickTimer: Timer?

    init(
        library: LibraryStore,
        lyricsService: LyricsService,
        onlineService: OnlineMusicService,
        settings: AppSettings
    ) {
        self.library = library
        self.lyricsService = lyricsService
        self.onlineService = onlineService
        self.settings = settings
        playbackMode = PlaybackMode.stored(
            UserDefaults.standard.string(forKey: SettingKey.playbackMode.rawValue)
        )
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

    /// 「继续收听」卡片用的队列标题。它不是来源本身——卡片播放时会换成歌曲
    /// 记住的 `lastSourceTitle`（上次真正播放它的列表），并跳过来源覆写。
    static let resumeSourceTitle = "继续收听"

    func play(song: Song, in songs: [Song], title: String) {
        let normalizedQueue = Song.uniqueList(songs.isEmpty ? [song] : songs)
        sourceQueue = normalizedQueue
        if title == Self.resumeSourceTitle {
            // "从上次的地方接着听"：来源显示这首歌上次真正被播放的队列，
            // 而不是把「继续收听」四个字盖上去；也不覆盖它记住的来源。
            queueTitle = song.lastSourceTitle ?? title
        } else {
            queueTitle = title
            song.lastSourceTitle = title
        }
        queue = orderedQueue(from: normalizedQueue, keepingFirst: song)
        queueRevision += 1
        currentIndex = queue.firstIndex(where: { $0.id == song.id }) ?? 0
        persistQueueContext()
        updateWidgetSnapshot()
        playCurrent(startAt: 0, autoplay: true)
    }

    /// 把一首歌插进当前队列并立即播放它（搜索关键词结果点歌用）。
    ///
    /// 不替换队列：插在当前歌曲之后（currentIndex + 1），所以播完这首后
    /// `next` 正好接回原队列里当前歌曲的下一首；原队列的歌与顺序都不动，
    /// 队列标题也保持原样。歌已经在队列里时直接跳到那一首，不重复添加。
    /// 当前没有可播的队列时退化为单曲队列。
    func playInserting(song: Song, title: String) {
        if let existing = queue.firstIndex(where: { $0.id == song.id }) {
            playQueueIndex(existing)
            return
        }
        guard !queue.isEmpty,
              let currentIndex,
              queue.indices.contains(currentIndex) else {
            play(song: song, in: [song], title: title)
            return
        }
        let insertIndex = currentIndex + 1
        queue.insert(song, at: insertIndex)
        // sourceQueue 是循环/模式切换重建队列的底稿：同样把它收进去，
        // 否则重建后这首就没了。位置不讲究——重建时会按模式重排。
        if !sourceQueue.contains(where: { $0.id == song.id }) {
            sourceQueue.append(song)
        }
        self.currentIndex = insertIndex
        stopAfterCurrentTrack = false
        queueRevision += 1
        persistQueueContext()
        updateWidgetSnapshot()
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
        case .random:
            // The queue keeps the given song first and shuffles the remainder,
            // so the opening track has to be chosen here — otherwise "播放全部"
            // in random mode always opened on track one.
            return songs.randomElement()
        case .heartFeel:
            // 心动围绕起点生长：先从列表第一首开起，随后的相似歌会插进队列。
            return songs.first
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
            // An item that failed, or one sitting at its end, ignores `rate` —
            // the play button simply did nothing until the user picked another
            // song. Reload from the top instead.
            if let item = avPlayer?.currentItem,
               item.status == .failed
                || (duration > 0 && currentTime >= duration - 0.35) {
                playCurrent(startAt: 0, autoplay: true)
                return
            }
            // Resume at the user's speed rather than at a hard-coded 1×.
            avPlayer?.rate = Float(rate)
        case .systemPlayer:
            // `MPMusicPlayerController` has no rate control; the row is disabled.
            systemPlayer.play()
        case .flacStream:
            guard let engine = flacEngine, engine.isPrepared else {
                playCurrent(startAt: currentTime, autoplay: true)
                return
            }
            if duration > 0, currentTime >= duration - 0.35 {
                playCurrent(startAt: 0, autoplay: true)
                return
            }
            engine.play()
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
        case .flacStream:
            flacEngine?.pause()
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

    /// Arms (or clears, with `nil`) the sleep timer. When it fires, a player
    /// that is still playing does not stop at once: it sets
    /// `stopAfterCurrentTrack` so the current song finishes naturally, and the
    /// pause happens at the track transition. A paused player still pauses
    /// straight away (nothing would "finish").
    func setSleepTimer(minutes: Int?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        guard let minutes, minutes > 0 else {
            sleepTimerEndDate = nil
            stopAfterCurrentTrack = false
            return
        }
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEndDate = end
        let timer = Timer(timeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sleepTimer = nil
                self.sleepTimerEndDate = nil
                if self.isPlaying {
                    AppLog.log("Sleep timer fired; stopping after the current track finishes")
                    self.stopAfterCurrentTrack = true
                } else {
                    self.pause(recordPlayed: false)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
    }

    func cancelSleepTimer() {
        setSleepTimer(minutes: nil)
    }

    /// Re-arms the sleep timer against the wall clock after a suspension.
    ///
    /// `Timer` does not advance while the app is suspended, so a 30-minute timer
    /// set before locking the phone would fire long after the user came back —
    /// or, if it had already expired while suspended, at an arbitrary moment.
    private func reconcileSleepTimer() {
        guard let end = sleepTimerEndDate else { return }
        let remaining = end.timeIntervalSinceNow
        if remaining <= 0 {
            AppLog.log("Sleep timer expired while suspended; stopping after the current track")
            sleepTimer?.invalidate()
            sleepTimer = nil
            sleepTimerEndDate = nil
            if isPlaying {
                stopAfterCurrentTrack = true
            } else {
                pause(recordPlayed: false)
            }
        } else if sleepTimer == nil || abs((sleepTimer?.fireDate.timeIntervalSinceNow ?? 0) - remaining) > 1 {
            setSleepTimer(minutes: max(1, Int(remaining / 60)))
        }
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
        case .systemPlayer, .flacStream, .none:
            pause(recordPlayed: false)
        }
    }

    func next() {
        // A manual skip is a fresh intent to keep listening.
        stopAfterCurrentTrack = false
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
        stopAfterCurrentTrack = false
        guard !queue.isEmpty, let previousIndex = resolvedPreviousIndex() else { return }
        playQueueIndex(previousIndex)
    }

    func playQueueIndex(_ index: Int) {
        guard queue.indices.contains(index) else { return }
        // The user just chose a song by hand: a pending sleep-timer stop was
        // armed against the *previous* song's natural end and no longer
        // describes their intent.
        stopAfterCurrentTrack = false
        currentIndex = index
        queueRevision += 1
        playCurrent(startAt: 0, autoplay: true)
    }

    /// Reorders the "接下来" list, which is the ONLY list the queue panel shows.
    ///
    /// `upcomingEntries` is the play order with the current song excluded, so
    /// the queue is rebuilt from it: the already-played prefix (empty in list
    /// repeat, which cycles) stays, the current song stays, and the reordered
    /// songs follow it.
    func moveUpcomingSongs(fromOffsets: IndexSet, toOffset: Int) {
        var ordered = upcomingEntries
        guard !ordered.isEmpty else { return }
        ordered.move(fromOffsets: fromOffsets, toOffset: toOffset)

        var prefix: [Song] = []
        if repeatMode != .all, let currentIndex, queue.indices.contains(currentIndex) {
            // Sequential / no repeat: keep everything up to and including the
            // current song where it is.
            prefix = Array(queue.prefix(currentIndex + 1))
        } else if let song = currentSong {
            prefix = [song]
        }
        queue = prefix + ordered.map(\.song)
        if let currentID = currentSong?.id,
           let newIndex = queue.firstIndex(where: { $0.id == currentID }) {
            currentIndex = newIndex
        }
        queueRevision += 1
        persistQueueContext()
    }

    /// Reorders the queue from a `List`'s `onMove`, which works on the whole
    /// queue rather than one row at a time.
    ///
    /// The current song keeps playing: only its index moves. `pendingNext` /
    /// `pendingPrevious` hold indices from the old order and are invalidated by
    /// the `queueRevision` bump.
    func moveQueueSongs(fromOffsets: IndexSet, toOffset: Int) {
        guard !queue.isEmpty else { return }
        var reordered = queue
        reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
        queue = reordered
        if let currentID = currentSong?.id,
           let newIndex = queue.firstIndex(where: { $0.id == currentID }) {
            currentIndex = newIndex
        }
        queueRevision += 1
        persistQueueContext()
    }

    /// Reorders the queue after a drag in the queue panel.
    ///
    /// `from`/`to` are indices into `queue` itself (the values carried by
    /// `QueueEntry.index`), not positions inside the "接下来" list, which wraps
    /// around in list repeat. The current song never leaves the queue, so its
    /// index is recomputed rather than preserved. `pendingNext`/`pendingPrevious`
    /// hold indices from the old order and are invalidated automatically by the
    /// `queueRevision` bump.
    func moveQueueSong(from: Int, to: Int) {
        guard queue.indices.contains(from),
              (0..<queue.count).contains(to),
              from != to else { return }
        let song = queue.remove(at: from)
        queue.insert(song, at: to)
        if let currentID = currentSong?.id,
           let newIndex = queue.firstIndex(where: { $0.id == currentID }) {
            currentIndex = newIndex
        } else if !(0..<queue.count).contains(currentIndex ?? -1) {
            currentIndex = queue.isEmpty ? nil : 0
        }
        queueRevision += 1
        persistQueueContext()
    }

    /// The progress bar is being dragged: the position on screen is the finger's,
    /// not the audio's.
    func previewSeek(to time: TimeInterval) {
        // Written only on the transition: the scrubber reports up to 30 times a
        // second, and every assignment to an observed property makes SwiftUI
        // re-evaluate the player even though the value has not changed.
        if !isPreviewingSeek {
            isPreviewingSeek = true
        }
        if !isScrubGestureActive {
            isScrubGestureActive = true
        }
        lastPreviewActivity = ProcessInfo.processInfo.systemUptime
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
        isScrubGestureActive = false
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
        case .flacStream:
            if let engine = flacEngine {
                let seconds = engine.currentTime
                if seconds.isFinite, seconds >= 0 {
                    currentTime = seconds
                }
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
        // Capture before clearing: the coalescing gate below is only for a
        // finger-driven seek, so it has to know whether this drop ended one.
        let wasScrubbing = isScrubGestureActive
        // The drop ends the gesture even when the request below is coalesced or
        // deferred; the position is settled by the seek or its watchdog.
        isScrubGestureActive = false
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
        // Only a finger needs coalescing. Programmatic seeks — restarting the
        // current song, resetting to the end of the queue — are single events and
        // were being swallowed when they landed within the window.
        if wasScrubbing, now - lastSeekRequestTime < Self.seekCoalesceWindow {
            AppLog.log(
                "Seek ignored (coalesced, \(String(format: "%.3f", now - lastSeekRequestTime))s since last): "
                    + "\(String(format: "%.2f", target))s"
            )
            return
        }
        lastSeekRequestTime = now
        seekCorrections = 0
        currentTime = target
        syncPlaybackAnchor()
        updateWidgetSnapshot(force: true)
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
            // 网络流不再“首次拖动就重建 precise asset”：远程 FLAC 加 precise
            // 标志要重新解析整个文件，弱网下要么等 8 秒以上、要么直接报
            // “无法完成此操作”（AVPlayerItem failed）。统一原地 seek；
            // 近似访问的落点偏差由 `finishSeeking` 里的校正 seek 兜底。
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
        case .flacStream:
            // FLAC 引擎的 seek 是本地算术（SEEKTABLE 字节偏移 + 丢弃差值样本），
            // 瞬时完成，不需要 watchdog/preview 语义。
            guard let engine = flacEngine, engine.isPrepared else {
                isPreviewingSeek = false
                return
            }
            let wasPlaying = isPlaying
            isSeekInFlight = false
            isPreviewingSeek = false
            engine.seek(to: target, autoplay: wasPlaying)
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
        isScrubGestureActive = false
        seekWatchdog?.cancel()
        seekWatchdog = nil
        isSeekInFlight = false
        seekTarget = nil
        nearEndTickCount = 0
        seekCorrections = 0
        cancelPreciseSwap()
        // Bumping the token invalidates a completion that is still in flight, so
        // it cannot resettle the position of the song that replaced it.
        seekToken += 1
    }

    /// Force-finishes a seek whose completion never arrived.
    private func armSeekWatchdog(token: Int) {
        seekWatchdog?.cancel()
        // 网络流的 seek 要从目标偏移重新拉数据，弱网下 2.5s 常常不够；提前
        // 强制结束会把播放恢复到旧位置。本地文件保持 2.5s，网络流放宽到 6s。
        let timeout: UInt64 = currentSong?.source == .online ? 6_000_000_000 : 2_500_000_000
        seekWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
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

    /// 后台用 precise asset 静默重建一个新 item，就绪并精确定位到**接管那一刻
    /// 的播放头**后，`replaceCurrentItem` 无缝接管当前播放。
    ///
    /// 在线 FLAC 的普通 asset 只有近似随机访问：seek 秒回，但解码器可能落在
    /// 按平均码率估算的字节偏移上，歌词与声音长期错位；precise asset 能把
    /// 解码器钉在拖动位置，但要在弱网下解析整个远程文件（十几秒甚至更久），
    /// 直接重建会卡住播放。所以两条通道与播放并行：起播（`prepareOnlineSong`）
    /// 与每次 seek 完成后都调度（幂等，进行中的任务不会被重启），一就绪就
    /// 接管——接管那一刻读当前播放头再定位，不会跳回旧目标。切歌与
    /// teardown（`resetSeekState`/`teardownCurrentBackend`）会取消两条通道。
    private func schedulePreciseSwap() {
        guard currentSong?.source == .online,
              !currentAssetUsesPreciseTiming,
              let url = currentStreamURL,
              let song = currentSong else { return }
        scheduleRemotePreciseSwap(url: url, songID: song.id)
        scheduleCachedStreamSwap(url: url, songID: song.id)
    }

    /// 通道一：远程 asset 开 precise 标志解析建索引。CDN 若带 seektable 或
    /// 带宽充裕，这条路最快；解析慢/失败则由通道二兜底。
    private func scheduleRemotePreciseSwap(url: URL, songID: UUID) {
        // 幂等：同一首歌、同一流地址，且解析仍在进行中 → 什么都不做。
        // 解析（远程 FLAC 精确建索引）是最贵的一步，起播后只需跑一次；
        // 之后每次 seek 再调度都直接复用——接管那一刻读实时播放头，
        // 期间的 seek 已经反映在 currentTime 里，目标自然是最新的。
        // 旧实现每次调度都 cancel + 新建 asset，解析互相踢掉永远跑不完。
        if preciseSwapTask != nil, preciseSwapURL == url {
            return
        }
        preciseSwapToken += 1
        let token = preciseSwapToken
        let asset = preciseSwapAsset ?? AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        preciseSwapAsset = asset
        preciseSwapURL = url
        preciseSwapTask?.cancel()
        preciseSwapTask = Task { @MainActor [weak self] in
            let startedAt = Date()
            AppLog.log("Precise swap started (parsing precise asset)")
            // 关键：**没有挂到 AVPlayer 上的 item 不会自行加载**，status 永远
            // 停在 .unknown——之前轮询 10 天 0 次成功的根因就在这。显式
            // `load(.duration)` 才真正驱动 precise 标志的全文件解析；解析完
            // 再建 item，status 立即为 readyToPlay。带 90s 上限防弱网挂死。
            await Self.loadDurationWithTimeout(asset, seconds: 90)
            let parseSeconds = Date().timeIntervalSince(startedAt)
            let item = AVPlayerItem(asset: asset)
            guard let self else { return }
            defer { if token == self.preciseSwapToken { self.preciseSwapTask = nil } }
            // 关键：把 item 挂到临时播放器（rate=0 不出声）才真正驱动媒体
            // 加载；未挂载的 item status 恒为 .unknown，轮询永远等不到。
            self.remotePrewarmPlayer = AVPlayer(playerItem: item)
            // waitForReady 兜底（挂载后远程 precise item 通常数秒内就绪）。
            let ready = await Self.waitForReady(item, timeout: 10)
            guard !Task.isCancelled, token == self.preciseSwapToken else { return }
            let elapsed = Int(Date().timeIntervalSince(startedAt))
            guard ready,
                  self.backend == .avPlayer,
                  self.currentSong?.id == songID,
                  self.avPlayer?.currentItem != nil else {
                self.remotePrewarmPlayer = nil
                AppLog.log(
                    ready
                        ? "Precise swap superseded after \(elapsed)s"
                        : "Precise swap timed out after \(elapsed)s (asset parse \(String(format: "%.1f", parseSeconds))s); keeping approximate playback"
                )
                return
            }
            // 定位到接管那一刻的播放头：期间发生过的 seek 已反映在
            // `currentTime` 里，不会把播放拽回调度时的旧位置。
            let target = self.currentTime
            await item.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            guard !Task.isCancelled, token == self.preciseSwapToken,
                  self.backend == .avPlayer,
                  self.currentSong?.id == songID else {
                self.remotePrewarmPlayer = nil
                return
            }
            AppLog.log(
                "Precise swap parse took \(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s"
            )
            self.swapInPreciseItem(item, at: target, source: "remote")
        }
    }

    /// 通道二：后台把整首歌下载到本地缓存，完成后用**本地** asset（建索引
    /// 瞬时）接管。远程 FLAC 头部嵌着封面图/元数据块，普通 asset 的 seek 按
    /// 平均码率估算字节偏移会整体偏移一个常数——解码器落在错误位置而时钟
    /// 报告目标值，歌词与声音错位。本地文件没有这个问题。
    ///
    /// - 起播 3 秒后才开始，让播放流先占住带宽；
    /// - 下载与远程解析并行，谁先就绪谁接管（先接管的把 `currentAssetUses
    ///   PreciseTiming` 置真，另一条通道自动放弃 swap 但下载照常完成入库）；
    /// - 缓存按 URL 哈希命名、总量 1GB 预算 LRU 淘汰，同一首歌下次播放
    ///   秒接管；
    /// - 切歌/teardown 取消下载。
    private func scheduleCachedStreamSwap(url: URL, songID: UUID) {
        if streamCacheTask != nil, streamCacheURL == url { return }
        streamCacheURL = url
        streamCacheTask?.cancel()
        let startedToken = preciseSwapToken
        streamCacheTask = Task { @MainActor [weak self] in
            defer { if startedToken == self?.preciseSwapToken { self?.streamCacheTask = nil } }
            // 起播流量先行。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            do {
                let destination = Self.streamCacheFileURL(for: url)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    let (temporary, response) = try await URLSession.shared.download(from: url)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode) else {
                        AppLog.log(
                            "Stream cache download rejected: status=\((response as? HTTPURLResponse)?.statusCode ?? -1)"
                        )
                        return
                    }
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: temporary, to: destination)
                    Self.trimStreamCacheBudget()
                }
                var sizeMB = 0
                if let values = try? destination.resourceValues(forKeys: [.fileSizeKey]),
                   let bytes = values.fileSize {
                    sizeMB = Int(bytes / 1_000_000)
                }
                AppLog.log("Stream cache ready: \(sizeMB)MB \(destination.lastPathComponent)")

                let asset = AVURLAsset(
                    url: destination,
                    options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
                )
                // 同远程通道：未挂载的 item 不加载，先显式驱动本地解析
                // （本地毫秒级），再建 item。
                await Self.loadDurationWithTimeout(asset, seconds: 10)
                let item = AVPlayerItem(asset: asset)
                // 同远程通道：item 必须挂到临时播放器（rate=0 不出声）才驱动
                // 加载，未挂载的 item status 恒为 .unknown。
                self?.cachedPrewarmPlayer = AVPlayer(playerItem: item)
                guard await Self.waitForReady(item, timeout: 10) else {
                    self?.cachedPrewarmPlayer = nil
                    AppLog.log("Stream cache swap aborted: local item not ready")
                    return
                }
                guard let self, !Task.isCancelled else { return }
                guard self.backend == .avPlayer,
                      self.currentSong?.id == songID,
                      !self.currentAssetUsesPreciseTiming,
                      self.avPlayer?.currentItem != nil else {
                    return
                }
                // 定位到接管那一刻的播放头（期间发生过的 seek 已在 currentTime 里）。
                let target = self.currentTime
                await item.seek(
                    to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero
                )
                guard !Task.isCancelled,
                      self.backend == .avPlayer,
                      self.currentSong?.id == songID,
                      !self.currentAssetUsesPreciseTiming else {
                    self.cachedPrewarmPlayer = nil
                    return
                }
                AppLog.log("Stream cache swap targeting \(String(format: "%.2f", target))s")
                self.swapInPreciseItem(item, at: target, source: "cached download")
            } catch is CancellationError {
                // 正常：切歌/teardown 取消。
            } catch {
                AppLog.log("Stream cache download failed: \(error.localizedDescription)")
            }
        }
    }

    /// 流缓存文件名：URL 的稳定哈希 + 原扩展名。
    private nonisolated static func streamCacheFileURL(for url: URL) -> URL {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in url.absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let ext = url.pathExtension.isEmpty ? "audio" : url.pathExtension
        return AppDirectories.streamCacheDirectory
            .appendingPathComponent("\(String(hash, radix: 36)).\(ext)")
    }

    /// 缓存总量预算：超过 1GB 时按修改时间从旧到新删，直到回到预算内。
    private nonisolated static func trimStreamCacheBudget() {
        let directory = AppDirectories.streamCacheDirectory
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        )) ?? []
        let files = contents.compactMap { url -> (URL, Date, Int64)? in
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else {
                return nil
            }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
        var total = files.reduce(Int64(0)) { $0 + $1.2 }
        let budget: Int64 = 1_000_000_000
        guard total > budget else { return }
        for (url, _, size) in files.sorted(by: { $0.1 < $1.1 }) {
            guard total > budget else { break }
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    /// 驱动 `AVURLAsset` 的（precise 标志）全文件解析，带超时：超时即取消
    /// 加载任务（`asset.load` 响应取消抛出），避免弱网挂死。同一 asset 实例
    /// 的部分加载状态保留，下次重试更快。
    private nonisolated static func loadDurationWithTimeout(
        _ asset: AVURLAsset,
        seconds: TimeInterval
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = try? await asset.load(.duration) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// 轮询等待 AVPlayerItem 就绪；超时/失败返回 false。轮询而不是 KVO，
    /// 是为了让取消语义保持简单（Task.isCancelled 即退出）。
    private nonisolated static func waitForReady(
        _ item: AVPlayerItem,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            switch item.status {
            case .readyToPlay:
                return true
            case .failed:
                return false
            default:
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }

    /// 无缝换上 precise item：解绑旧观察 → `replaceCurrentItem` → 重挂周期
    /// 时钟观察 → 按当前播放状态恢复。新 item 已就绪并定位到目标，所以切换
    /// 后立即从精确位置发声（与近似位置的差距就是这次的小跳变）。
    private func swapInPreciseItem(_ item: AVPlayerItem, at target: TimeInterval, source: String) {
        guard let avPlayer, backend == .avPlayer else { return }
        let wasPlaying = isPlaying
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, observed === self.avPlayer?.currentItem else { return }
                if observed.status == .failed {
                    AppLog.log(
                        "Precise swap item failed: \(observed.error?.localizedDescription ?? "unknown")"
                    )
                }
            }
        }
        // 关键：同一 AVPlayerItem 不能同时挂在两个播放器上（编程错误，真机
        // 直接崩溃——正是拖进度条触发 precise swap 接管时的崩溃）。先把 item
        // 从临时预热播放器上摘下来，再挂到主播放器。
        remotePrewarmPlayer?.replaceCurrentItem(with: nil)
        cachedPrewarmPlayer?.replaceCurrentItem(with: nil)
        remotePrewarmPlayer = nil
        cachedPrewarmPlayer = nil
        avPlayer.replaceCurrentItem(with: item)
        if let timeObserver {
            avPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let observedItem = item
            Task { @MainActor [weak self] in
                guard let self, self.avPlayer?.currentItem === observedItem else { return }
                self.handleAVTimeUpdate(time)
            }
        }
        currentTime = target
        syncPlaybackAnchor()
        currentAssetUsesPreciseTiming = true
        updateLyricIndex()
        AppLog.log(
            "Precise swap done via \(source) at \(String(format: "%.2f", target))s (wasPlaying=\(wasPlaying))"
        )
        if wasPlaying {
            startPlaybackWithFade(crossfadeFadeIn: false)
        } else {
            avPlayer.pause()
        }
        updateNowPlayingElapsed()
        // 精确接管完成：远程解析任务不再需要（下载通道由它自己的
        // currentAssetUsesPreciseTiming 守卫放弃 swap，但会继续把文件缓存完）。
        cancelRemotePreciseSwap()
    }

    /// 只取消远程解析通道（接管成功后调用；下载通道继续完成缓存）。
    private func cancelRemotePreciseSwap() {
        preciseSwapToken += 1
        preciseSwapTask?.cancel()
        preciseSwapTask = nil
        preciseSwapAsset = nil
        preciseSwapURL = nil
        remotePrewarmPlayer = nil
    }

    /// 取消两条通道（切歌 / teardown）。
    private func cancelPreciseSwap() {
        preciseSwapToken += 1
        preciseSwapTask?.cancel()
        preciseSwapTask = nil
        preciseSwapAsset = nil
        preciseSwapURL = nil
        remotePrewarmPlayer = nil
        streamCacheTask?.cancel()
        streamCacheTask = nil
        streamCacheURL = nil
        cachedPrewarmPlayer = nil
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
        isRebuildingForSeek = false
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
        // 网络流用普通 asset，seek 是近似随机访问：落点偏差超过 1.5s 时补一次
        // 校正 seek（每次拖动最多一次），避免“时钟到了、声音没到”的旧毛病
        // 在去掉 precise 重建后回来。
        if completed,
           currentSong?.source == .online,
           seekCorrections < 1,
           abs(drift) > 1.5 {
            seekCorrections += 1
            AppLog.log(
                "Seek drift \(String(format: "%+.2f", drift))s exceeds tolerance; correcting once"
            )
            seekInPlace(to: requested)
            return
        }
        currentTime = landed
        syncPlaybackAnchor()
        updateLyricIndex()
        resumeIfNeeded(resumePlayback)
        updateNowPlayingElapsed()
        schedulePreciseSwap()
    }

    /// Restarts audio that was paused by `seek(to:)`.
    ///
    /// The pause exists so the decoder flushes before the new position is applied;
    /// without this the player stayed paused after every scrub on a playing song.
    private func resumeIfNeeded(_ resumePlayback: Bool) {
        guard resumePlayback, backend == .avPlayer, let avPlayer else { return }
        guard avPlayer.timeControlStatus != .playing else { return }
        // 恢复暂停保持 0.09 s 的短斜坡：交叉淡入是为"两首歌接缝"设计的，
        // 恢复播放不该等 3 s 才到正常音量。
        startPlaybackWithFade(crossfadeFadeIn: false)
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

    // MARK: - 相似歌曲补队列（随机 + 心动共用）

    /// 把相似歌曲随机插进队列中段。
    ///
    /// 随机与心动两种模式共用：随机是"固定随机"（队列顺序定了就不变），插进
    /// 相似歌不会破坏已定的顺序，只会让中段慢慢长出同类——陈粒《虚拟》后面
    /// 随机位置冒出陈粒《走马》。心动则是这个行为的专属开关。
    ///
    /// 每首歌播起后取一次（`heartFeelSeededFor` 防重复），过滤已在队列的，
    /// 逐条插到当前歌之后（含队尾）的随机位置。曲源 id 在线歌直接取，
    /// 本地歌走评论那套搜索匹配（同标题/歌手/时长，带缓存）——匹配不到在线
    /// 对应版本的本地歌没有曲源，跳过。一次最多 8 首，失败静默，下首再试。
    func startHeartFeelTopUpIfNeeded() {
        guard playbackMode == .random || playbackMode == .heartFeel else { return }
        guard let song = currentSong else { return }
        guard heartFeelSeededFor != song.id else { return }
        heartFeelSeededFor = song.id
        let seedSong = song
        heartFeelTask?.cancel()
        heartFeelTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // 本地歌先花一次搜索匹配到网易云的对应版本，再拿相似歌。
                guard let sourceID = await self.onlineService.similarSourceExternalID(for: seedSong) else {
                    return
                }
                let tracks = try await self.onlineService.similarTracks(externalID: sourceID)
                guard !Task.isCancelled,
                      self.playbackMode == .random || self.playbackMode == .heartFeel,
                      self.currentSong?.id == seedSong.id else { return }
                let fresh = tracks.filter { track in
                    !self.queue.contains { $0.externalID == track.externalID }
                }
                let seeded = Array(fresh.prefix(8))
                guard !seeded.isEmpty else { return }
                // 落库拿到队列用的 Song 行（不拉封面：它们播到时自会取）。
                let songs = await self.library.addOnlineSongs(
                    seeded,
                    announce: false,
                    fetchArtwork: false
                ) { track in
                    await self.onlineService.artworkData(for: track)
                }
                guard !Task.isCancelled,
                      self.playbackMode == .random || self.playbackMode == .heartFeel else { return }
                self.insertHeartFeelSongs(songs)
                AppLog.log("Heart-feel: inserted \(songs.count) similar songs for '\(seedSong.title)'")
            } catch {
                // 推荐失败不发声：补队列只是队列的一个生长方向，不是一条必须
                // 成功的请求。下一首歌播起时会再试。
                AppLog.log("Heart-feel top-up failed: \(error.localizedDescription)")
            }
        }
    }

    /// 把补进来的歌逐条插到"当前歌之后"的随机位置。
    ///
    /// 插入点全部落在 `currentIndex` 之后，`currentIndex` 本身不用移动；
    /// `queueRevision += 1` 让 pendingNext/Previous 失效——这是队列重排的既定
    /// 约定，跳歌不会因此跳错。
    private func insertHeartFeelSongs(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        if let currentIndex {
            var lower = currentIndex + 1
            for song in songs {
                let upper = max(lower, queue.count)
                let position = Int.random(in: lower...upper)
                queue.insert(song, at: position)
                lower = position + 1
            }
        } else {
            queue.append(contentsOf: songs)
        }
        queueRevision += 1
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
        updateWidgetSnapshot()
    }

    func restoreLastSession(from songs: [Song]) async {
        restoreLastSessionImmediately(from: songs)
    }

    func refreshCurrentSong() {
        guard let song = currentSong else { return }
        ensureLyricsLoaded(for: song, force: true)
    }

    func refreshNowPlaying() {
        updateNowPlaying()
    }

    func refreshPlaybackState() {
        reconcileSleepTimer()
        // A scrub cannot survive the app leaving the foreground, and its gesture
        // is cancelled without `seek(to:)` ever running, so the previewed
        // position would otherwise stay frozen for the rest of the song.
        isPreviewingSeek = false
        seekTarget = nil
        resetSeekState()
        switch backend {
        case .avPlayer:
            // 不再用 forced 按“某一瞬间”的 timeControlStatus 覆盖状态：从锁屏 /
            // 控制中心回来时音频会话/播放器可能还没恢复，瞬时读到的 .paused
            // 会把内部状态与锁屏都写成暂停，而实际播放随后继续。
            // 这里只按播放器的真实状态校正标志，且只有 rate 真的为 0 才算暂停。
            if let avPlayer {
                let status = avPlayer.timeControlStatus
                if status == .playing || status == .waitingToPlayAtSpecifiedRate {
                    if !isPlaying {
                        isPlaying = true
                    }
                    isBuffering = status == .waitingToPlayAtSpecifiedRate
                } else if avPlayer.rate == 0, isPlaying {
                    isPlaying = false
                    isBuffering = false
                    playbackAnchorDate = nil
                }
                // The wall-clock extrapolation below drifts across a suspension, so
                // the real position is re-read once the app is active again.
                let seconds = avPlayer.currentTime().seconds
                if seconds.isFinite {
                    currentTime = max(0, seconds)
                }
            } else {
                isPlaying = false
            }
        case .systemPlayer:
            isPlaying = systemPlayer.playbackState == .playing
            isBuffering = false
        case .flacStream:
            isPlaying = flacEngine?.isPlaying ?? false
            isBuffering = false
            if let engine = flacEngine {
                let seconds = engine.currentTime
                if seconds.isFinite, seconds >= 0 {
                    currentTime = seconds
                }
            }
        case .none:
            break
        }
        // Always, for every backend: the queue can have moved on while the app
        // was away, and the lyric document then belongs to a song that is no
        // longer playing. This is what puts the bar back on the right line (and
        // re-reads a sidecar `.lrc` the user may have added meanwhile).
        resyncLyricsForCurrentSong(reload: true)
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
        // The online-like mirror happens through `library.onFavoriteToggled`
        // (wired in the app entry), which every favorite path shares. This
        // method used to run its own duplicate sync on top of that.
        library.toggleFavorite(song)
        updateNowPlaying()
    }

    /// (Removed) the player used to run its own online-like sync here; the
    /// shared `library.onFavoriteToggled` hook in the app entry covers every
    /// favorite path, so this private copy would have double-written the like.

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
            lyricsSongID = nil
            currentLyricIndex = nil
            nowPlayingService.clear()
            UserDefaults.standard.removeObject(forKey: SettingKey.lastSongID.rawValue)
        } else if let song = currentSong {
            currentIndex = queue.firstIndex { $0.id == song.id }
        }
    }

    /// Drops all playback state after the library has been erased. The player
    /// holds strong references to Song rows, so this must run before the rows
    /// are deleted, otherwise the interface can briefly keep showing a song that
    /// no longer exists.
    func resetAfterDataClear() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepTimerEndDate = nil
        teardownCurrentBackend()
        // Invalidates any in-flight seek and its watchdog, so a late callback
        // cannot republish a position or resume a song that no longer exists.
        isPreviewingSeek = false
        pendingSeekWasPlaying = false
        resetSeekState()
        pendingStartAt = 0
        pendingAutoplay = false
        isRebuildingForSeek = false
        systemSeekStartedAt = 0
        lastPreviewActivity = 0
        playbackAnchorDate = nil
        wasPlayingBeforeInterruption = false
        currentSong = nil
        queue = []
        sourceQueue = []
        queueTitle = "播放列表"
        currentIndex = nil
        currentTime = 0
        duration = 0
        isPlaying = false
        isBuffering = false
        pendingNext = nil
        pendingPrevious = nil
        lastTrackEndHandled = nil
        cachedSystemLyrics = nil
        lyricsDocument = .empty
        lyricsState = .unavailable
        lyricsSongID = nil
        currentLyricIndex = nil
        lyricsOffset = 0
        rate = 1
        positionRevision += 1
        queueRevision += 1
        nowPlayingService.clear()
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
        onlineQualityRetryCount = 0
        autoMixTask?.cancel()
        autoMixTask = nil
        autoMixPlan = nil
        let incomingFromAutoMix = pendingAutoMixTransition
        pendingAutoMixTransition = false
        if !incomingFromAutoMix { transitionPlan = nil }
        let autoMixStart = pendingAutoMixStartOffset
        pendingAutoMixStartOffset = nil
        // 音质徽标随歌曲重置：只有在线取流成功后才重新赋值
        currentStreamQuality = nil
        // A fresh start of the same song (repeat-one, or the user replaying it)
        // must be allowed to reach its end again.
        if lastTrackEndHandled?.songID != song.id {
            lastTrackEndHandled = nil
        }
        lyricsOffset = storedLyricsOffset(for: song.id)
        duration = max(song.duration, 0)
        // The now-playing payload looks the cover up synchronously and cannot wait
        // for a decode, so anything not already cached is decoded now — while the
        // song is starting — and the payload is rebuilt when it lands.
        // 必须以「2048 全分辨率那把」为准：缓存里只有 600/900 的列表图不算就绪，
        // 否则锁屏会拿小图生成 3:4 预览/静态视频（放大糊，且被缓存锁死）。
        if ArtworkImageCache.shared.lockScreenImage(for: song) == nil {
            warmArtwork(for: song)
        }
        // Always the position the caller asked for. An earlier version resumed
        // from the song's stored `lastPosition` here, and that was a mistake: a
        // stale or wrong stored value made the song open tens of seconds in, while
        // the player's own clock could disagree with it — the lyrics then followed
        // the stored number and the audio played somewhere else entirely. Starting
        // where the caller says is the only predictable behaviour.
        currentTime = min(max(0, autoMixStart ?? startAt), max(duration - 0.1, 0))
        AppLog.log(
            "Playback starts at \(String(format: "%.2f", currentTime))s of \(String(format: "%.2f", duration))s"
        )
        syncPlaybackAnchor()
        // Lyrics of the previous song would otherwise be matched against this
        // song's position until the new document loads.
        lyricsDocument = .empty
        lyricsState = .loading
        lyricsSongID = nil
        currentLyricIndex = nil
        // A seek belonging to the previous song must not bleed into this one.
        isPreviewingSeek = false
        seekTarget = nil
        resetSeekState()
        // The line context of the new song is new even when its index happens to
        // be the same number as the old one's.
        positionRevision += 1
        // Only an online resolution can set this; clearing it here keeps the
        // state from leaking onto the next song, which may be a local file.
        isPreviewOnly = false

        if song.source == .imported, let url = song.localURL {
            // A sandbox file is a real file URL, and seeking in one is reliable.
            prepareAVPlayer(url: url, song: song, startAt: currentTime, autoplay: autoplay)
        } else if song.source == .online {
            // The stream URL does not exist yet: it has to be requested from the
            // provider, which makes this the only asynchronous branch here.
            prepareOnlineSong(song, autoplay: autoplay)
        } else if let id = song.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id),
                  let assetURL = item.assetURL {
            // The library item plays directly. `prepareAVPlayer` asks for precise
            // duration and timing on the asset, which is what makes seeking exact;
            // without it AVFoundation falls back to approximate random access and
            // the clock moves while the decoder does not.
            prepareAVPlayer(
                url: assetURL,
                song: song,
                startAt: currentTime,
                autoplay: autoplay
            )
        } else if let id = song.mediaLibraryID,
                  let item = MediaLibraryService.mediaItem(withPersistentID: id) {
            prepareSystemPlayer(around: song, item: item, startAt: currentTime, autoplay: autoplay)
        } else {
            // Nothing can play this. The previous backend has to go too: without
            // it the old song keeps sounding while the interface already shows
            // the new one, and no control can stop it.
            teardownCurrentBackend()
            isPlaying = false
            isBuffering = false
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

        ensureLyricsLoaded(for: song)
        prepareAutoMixPlan(for: song)
        prepareMotionCover(for: song)
    }

    /// 预取动态封面并刷新锁屏 payload。
    ///
    /// 播放页打开时会拿到同一份 `MotionCoverStore` 缓存；这里的意义是让锁屏
    /// 不依赖“用户是否已经打开播放页”。
    private func prepareMotionCover(for song: Song) {
        motionCoverTask?.cancel()
        guard settings.motionArtworkEnabled,
              UIDevice.current.userInterfaceIdiom == .phone,
              !UIAccessibility.isReduceMotionEnabled,
              !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }

        let songID = song.id
        let query = MotionCoverQuery(
            songID: song.id,
            title: song.title,
            artist: song.displayArtist,
            album: song.album,
            duration: song.duration
        )
        let externalID = song.externalID
        let providerID = song.onlineProviderID
        let isOnline = song.source == .online
        let title = song.title
        let artist = song.displayArtist
        let duration = song.duration

        motionCoverTask = Task { @MainActor [weak self] in
            // 3:4 来源两个都试：Apple 优先，miss 才网易云直连；网易云素材也要
            // 过 3:4 校验。都拿不到就静态全屏（1:1 视频一律弃用）。
            let url = await MotionCoverStore.shared.resolve(for: query) {
                guard let self else { return nil }
                return try await self.onlineService.dynamicCoverURL(
                    externalID: externalID,
                    providerID: providerID,
                    isOnline: isOnline,
                    title: title,
                    artist: artist,
                    duration: duration
                )
            }

            guard let self, !Task.isCancelled, self.currentSong?.id == songID else { return }
            self.updateNowPlaying()
        }
    }

    /// 预分析当前曲目与下一首（仅本地文件），生成这次切歌的衔接计划。
    /// 在线曲目不做下载分析，规划器自动退回固定淡化/不跳开头。
    private func prepareAutoMixPlan(for song: Song) {
        let configuration = settings.autoMixConfiguration
        guard configuration.mode != .off else {
            autoMixPlan = nil
            return
        }
        guard let nextIndex = resolvedNextIndex(),
              queue.indices.contains(nextIndex) else {
            autoMixPlan = nil
            return
        }
        let nextSong = queue[nextIndex]
        let outgoingID = song.id
        let incomingID = nextSong.id
        let outgoingDuration = max(song.duration, duration)
        let outgoingURL = song.localURL
        let incomingURL = nextSong.localURL
        autoMixTask?.cancel()
        autoMixTask = Task { [weak self] in
            var outgoingAnalysis: AutoMixAnalysis?
            var incomingAnalysis: AutoMixAnalysis?
            if let outgoingURL {
                outgoingAnalysis = await AutoMixAnalyzer.shared.analysis(for: outgoingID, url: outgoingURL)
            }
            if let incomingURL {
                incomingAnalysis = await AutoMixAnalyzer.shared.analysis(for: incomingID, url: incomingURL)
            }
            guard !Task.isCancelled, let self else { return }
            guard self.currentSong?.id == outgoingID else { return }
            let plan = AutoMixPlanner.plan(
                configuration: configuration,
                outgoingDuration: outgoingDuration,
                incomingAnalysis: incomingAnalysis,
                outgoingAnalysis: outgoingAnalysis
            )
            self.autoMixPlan = plan
            AppLog.log(
                "AutoMix plan: mode=\(configuration.mode.rawValue) "
                    + "lead=\(String(format: "%.2f", plan?.outgoingLeadTime ?? 0))s "
                    + "incomingOffset=\(String(format: "%.2f", plan?.incomingStartOffset ?? 0))s"
            )
        }
    }

    /// 在线 FLAC 流：准备自研精确引擎后端（见 FLACStreamEngine）。
    ///
    /// seek 由 SEEKTABLE 字节偏移 + 差值样本丢弃实现，采样级精确、瞬时、只拉
    /// 目标段；进度时钟是 AVAudioPlayerNode 的采样计数。引擎起不来或运行中
    /// 致命失败时回退 AVPlayer（保留旧的 approximate + 后台接管行为）。
    private func prepareFLACStreamEngine(url: URL, song: Song, startAt: TimeInterval, autoplay: Bool) {
        carryOverPlayerForCrossfade()
        teardownCurrentBackend()
        crossfadeTriggered = false
        currentStreamURL = url
        // 本后端没有 approximate 概念：时钟即采样计数。
        currentAssetUsesPreciseTiming = true
        let engine = FLACStreamEngine(url: url)
        flacEngine = engine
        backend = .flacStream
        duration = max(song.duration, 0)
        isBuffering = true
        let songID = song.id

        engine.onEnded = { [weak self] in
            guard let self, self.currentSong?.id == songID, self.backend == .flacStream else { return }
            self.currentTime = max(self.duration, self.currentTime)
            self.updateNowPlayingElapsed()
            self.handleTrackEnded()
        }
        engine.onError = { [weak self] message in
            guard let self,
                  self.currentSong?.id == songID,
                  self.backend == .flacStream,
                  self.flacEngine === engine else { return }
            AppLog.log("FLAC engine fatal error; falling back to AVPlayer: \(message)")
            self.fallbackToAVPlayer(url: url, song: song, startAt: self.currentTime, autoplay: self.isPlaying)
        }

        engine.prepare { [weak self] result in
            guard let self else { return }
            guard self.backend == .flacStream,
                  self.flacEngine === engine,
                  self.currentSong?.id == songID else {
                engine.stop()
                return
            }
            switch result {
            case .success:
                self.isBuffering = false
                self.startFLACTickTimer()
                self.currentTime = min(max(0, startAt), max(self.duration - 0.1, 0))
                engine.start(at: self.currentTime, autoplay: autoplay)
                self.isPlaying = autoplay
                self.syncPlaybackAnchor()
                self.updateNowPlaying()
                AppLog.log("FLAC engine backend started for \(song.title)")
            case .failure(let error):
                AppLog.log("FLAC engine prepare failed; falling back to AVPlayer: \(error.localizedDescription)")
                self.fallbackToAVPlayer(url: url, song: song, startAt: startAt, autoplay: autoplay)
            }
        }
    }

    /// FLAC 引擎不可用时的 AVPlayer 回退。
    private func fallbackToAVPlayer(url: URL, song: Song, startAt: TimeInterval, autoplay: Bool) {
        guard backend == .flacStream, currentSong?.id == song.id else { return }
        stopFLACTickTimer()
        flacEngine?.stop()
        flacEngine = nil
        backend = .none
        prepareAVPlayer(url: url, song: song, startAt: startAt, autoplay: autoplay, preciseTiming: false)
        schedulePreciseSwap()
    }

    private func startFLACTickTimer() {
        stopFLACTickTimer()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.handleFLACTimeUpdate()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        flacTickTimer = timer
    }

    private func stopFLACTickTimer() {
        flacTickTimer?.invalidate()
        flacTickTimer = nil
    }

    /// FLAC 后端的进度 tick：与 handleAVTimeUpdate 等价的推进逻辑。
    /// 交叉淡入淡出暂不适用本后端（guard 见 maybeTriggerCrossfade），
    /// 播完走 checkPlaybackEnd 正常推进队列。
    private func handleFLACTimeUpdate() {
        guard backend == .flacStream, let engine = flacEngine else { return }
        let seconds = engine.currentTime
        guard seconds.isFinite else { return }
        if !isPreviewingSeek {
            currentTime = max(0, seconds)
            syncPlaybackAnchor()
        }
        if !isPreviewingSeek {
            ensureLyricsMatchCurrentSong()
            updateLyricIndex()
        }
        updateNowPlayingElapsed()
        updateWidgetSnapshot()
        checkPlaybackEnd(at: seconds)
    }

    private func prepareAVPlayer(
        url: URL,
        song: Song,
        startAt: TimeInterval,
        autoplay: Bool,
        preciseTiming: Bool = true
    ) {
        AppLog.log(
            "Preparing AVPlayer: \(url.absoluteString) precise=\(preciseTiming)"
        )
        carryOverPlayerForCrossfade()
        teardownCurrentBackend()
        crossfadeTriggered = false
        currentStreamURL = url
        currentAssetUsesPreciseTiming = preciseTiming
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
        //
        // Online streams keep `preciseTiming: false`: a remote FLAC asset with
        // the precise flag can stay `.unknown` until a large part of the file
        // has downloaded — at start *and* on the first seek (the rebuild attempt
        // timed out or failed outright on weak networks). Seeks go in-place on
        // this fast asset so the UI reacts instantly; afterwards
        // `schedulePreciseSwap` silently rebuilds with the precise asset and
        // takes over seamlessly, which is what actually pins the decoder to the
        // dropped position.
        let asset = preciseTiming
            ? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            : AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                // `invalidate()` does not unqueue a callback that is already on
                // its way, so the item has to prove it is still the one loaded.
                guard let self, item === self.avPlayer?.currentItem else { return }
                self.handleAVPlayerItemStatus(item, autoplay: autoplay)
            }
        }
        let player = AVPlayer(playerItem: item)
        // 起播不等缓冲水位：默认 `true` 会让在线 FLAC 等到缓冲足够才出声，
        // 切歌/起播要多等一拍。缓冲卡顿由 `startBufferWatchdog` 兜底（超时降档）。
        player.automaticallyWaitsToMinimizeStalling = false
        // Keeps the output quiet, so a new track can fade in instead of starting
        // with a click on the very first sample.
        player.volume = 1
        timeControlObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self] player, _ in
            Task { @MainActor in
                // 旧播放器的回调可能在新播放器接管后才排队到达（切歌/seek rebuild
                // 会先 pause 旧播放器）。不校验身份的话，它的 `.paused` 会把新
                // 播放器的 isPlaying 改成 false，锁屏/控制中心随之显示暂停，
                // 而实际音频仍在播放。
                guard let self, player === self.avPlayer else { return }
                self.handleTimeControlStatus(player.timeControlStatus)
            }
        }
        player.actionAtItemEnd = .pause
        avPlayer = player
        backend = .avPlayer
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

    /// Fetches a playable URL for an online song and starts it.
    ///
    /// The URL is requested here rather than stored on the song. Providers sign
    /// their CDN links and they expire within the hour, so a value persisted
    /// alongside the queue would be dead by the next launch. This is the iOS
    /// equivalent of the desktop build's `sylara://stream` proxy: the same
    /// "resolve on demand, never persist" rule, without a local server.
    private func prepareOnlineSong(_ song: Song, autoplay: Bool) {
        teardownCurrentBackend()
        // Restoring the last session must not touch the network. The song is
        // shown as paused with its stored metadata, and `resume()` prepares it
        // for real when the user taps play — its `.none` backend case already
        // re-enters `playCurrent`.
        guard autoplay else {
            isPlaying = false
            isBuffering = false
            return
        }
        // Nothing is playable yet, but the interface should say "缓冲中" rather
        // than claim a paused song. The flag is cleared by whichever outcome
        // arrives below.
        isBuffering = true
        let songID = song.id
        onlineResolveToken += 1
        let token = onlineResolveToken
        AppLog.log(
            "Resolving online stream: \(song.title) "
                + "(provider=\(song.onlineProviderID ?? "nil"), id=\(song.externalID ?? "nil"))"
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let resolution = try await self.onlineService.resolveStream(for: song)
                // The user may have skipped on while the provider was answering.
                // Starting this stream now would play the wrong song under the
                // right song's name — the exact failure the seek work removed
                // from the local path.
                guard token == self.onlineResolveToken, self.currentSong?.id == songID else {
                    AppLog.log("Online stream resolved but superseded; discarding")
                    return
                }
                AppLog.log(
                    "Online stream resolved as \(resolution.source.label)"
                        + (resolution.isPreview ? " (preview)" : "")
                        + ": \(resolution.url.absoluteString)"
                )
                self.isPreviewOnly = resolution.isPreview
                self.currentStreamQuality = resolution.quality
                // FLAC 在线流走自研精确引擎（SEEKTABLE + Range 拉取 + libFLAC
                // 解码），seek 采样级精确且只拉目标段；引擎起不来时回退 AVPlayer。
                if FLACStreamEngine.isSupportedURL(resolution.url) {
                    self.prepareFLACStreamEngine(
                        url: resolution.url,
                        song: song,
                        startAt: self.currentTime,
                        autoplay: autoplay
                    )
                } else {
                    self.prepareAVPlayer(
                        url: resolution.url,
                        song: song,
                        startAt: self.currentTime,
                        autoplay: autoplay,
                        preciseTiming: false
                    )
                }
                // 解析与播放并行：precise asset 的全文件解析要十几秒，
                // 从起播就开始准备，用户拖动时大概率已就绪可无缝接管。
                self.schedulePreciseSwap()
                // Said once per song start, not as a dialog: the song is
                // playing, the user just needs to know it will stop early and
                // why. When the entitlement account had to be bypassed, that
                // reason is already in the note and is more useful than
                // "试听".
                if resolution.isPreview {
                    let seconds = resolution.previewSeconds ?? 30
                    self.library.notify(
                        resolution.note ?? "《\(song.title)》当前只能试听 \(seconds) 秒：会员权益没有覆盖到这首。"
                    )
                } else if let note = resolution.note {
                    self.library.notify(note)
                }
            } catch {
                guard token == self.onlineResolveToken, self.currentSong?.id == songID else {
                    return
                }
                self.isBuffering = false
                self.isPlaying = false
                self.isPreviewOnly = false
                AppLog.log("Online stream resolve failed: \(error.localizedDescription)")
                // `noStream` used to be the only answer for "not playable", and
                // it hid two very different causes. Name the one that applies:
                // a membership the user can fix, an album they would have to
                // buy, or a track that is simply gone.
                let presentation: AppErrorPresentation
                switch (error as? OnlineMusicError) {
                case .some(.membershipRequired):
                    presentation = AppErrorPresentation(
                        title: "仅限会员播放",
                        message: "这首歌需要会员才能播放。如果已经指定了权益账号，"
                            + "检查一下它的登录状态是否还有效。"
                    )
                case .some(.purchaseRequired):
                    presentation = AppErrorPresentation(
                        title: "需要购买数字专辑",
                        message: "这首歌属于付费数字专辑，会员权益不包含它，"
                            + "需要在网易云里单独购买后才能播放。"
                    )
                case .some(.noStream):
                    presentation = AppErrorPresentation(
                        title: "无法播放在线歌曲",
                        message: "这首歌暂时没有可用音源，可能已下架或受版权限制。"
                    )
                default:
                    presentation = AppErrorPresentation(
                        title: "无法播放在线歌曲",
                        message: error.localizedDescription
                    )
                }
                self.library.errorPresentation = presentation
            }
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
            finishPreciseSeekIfNeeded()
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
                guard let self, item === self.avPlayer?.currentItem else { return }
                self.currentTime = landed.isFinite ? max(0, landed) : startAt
                self.syncPlaybackAnchor()
                self.finishPreciseSeekIfNeeded()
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

    /// 清掉“重建精确 asset 以完成 seek”的标记；普通起播调用时是 no-op。
    private func finishPreciseSeekIfNeeded() {
        guard isSeekInFlight || isPreviewingSeek else { return }
        isPreviewingSeek = false
        isSeekInFlight = false
        positionRevision += 1
    }

    /// Activates the session and starts the audio, after any initial seek landed.
    private func beginPlaybackAfterPrepare() {
        defer { isRebuildingForSeek = false }
        do {
            try activateAudioSession()
            startPlaybackWithFade(crossfadeFadeIn: true)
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
        // Captured here, on the main actor: reading the model again after the
        // await would risk a fault on an invalidated object.
        let onlineArtworkURL = song.onlineArtworkURL.flatMap(URL.init(string:))
        Task { @MainActor [weak self] in
            let lockSide = AnimatedArtworkAspect.lockScreenArtworkSide
            guard let image = await ArtworkImageCache.shared.decodedArtwork(
                artworkData: artworkData,
                mediaLibraryID: mediaLibraryID,
                onlineArtworkURL: onlineArtworkURL,
                maxSide: lockSide
            ) else { return }
            ArtworkImageCache.shared.store(
                image,
                songID: songID,
                artworkKey: artworkKey,
                maxSide: lockSide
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

    /// Starts (or restarts) the audio with a fade-in.
    ///
    /// `play()` begins at full volume on the first sample of whatever the decoder
    /// produces, which is audible as a faint click on loud masters and after a
    /// pause; a short ramp removes it without making the start feel slow.
    /// `AVPlayer.volume` has no fade-aware setter, so the ramp is stepped.
    /// `crossfadeFadeIn` 用于歌曲接缝：交叉淡入淡出开启时，淡入用同一时长，
    /// 与旧曲的淡出对称重叠。暂停恢复等非接缝场景保持短斜坡。
    private func startPlaybackWithFade(crossfadeFadeIn: Bool) {
        guard let avPlayer else { return }
        let plan = transitionPlan
        let incomingRate = crossfadeFadeIn ? (plan?.incomingRate ?? 1) : 1
        let normalRate = Float(rate)
        let target = Float(rate * incomingRate)
        avPlayer.volume = 0
        avPlayer.rate = target
        let configuration = settings.autoMixConfiguration
        let fade = (crossfadeFadeIn && configuration.mode != .off)
            ? (plan?.transitionDuration ?? settings.playerCrossfadeSeconds)
            : 0
        if fade > 0 {
            let curve = plan?.fadeCurve ?? configuration.fadeCurve
            let steps = 30
            let interval = fade / Double(steps)
            for step in 1...steps {
                let volume = curve.incomingVolume(Double(step) / Double(steps))
                DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(step)) { [weak avPlayer] in
                    avPlayer?.volume = volume
                }
            }
            if incomingRate != 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.05) { [weak avPlayer] in
                    avPlayer?.rate = normalRate
                }
            }
        } else {
            let steps = 6
            for step in 1...steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.015 * Double(step)) { [weak avPlayer] in
                    avPlayer?.volume = Float(step) / Float(steps)
                }
            }
        }
        isPlaying = true
        isBuffering = avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
        syncPlaybackAnchor()
        updateNowPlayingElapsed()
    }

    /// 真正的交叉淡入淡出需要两个播放器重叠：旧曲淡出的同时新曲淡入。
    ///
    /// `teardownCurrentBackend` 会立刻暂停并丢弃当前播放器，所以在这里先"搬家"：
    /// 摘掉旧播放器的 timeObserver 和两个 KVO 观察（新曲的状态不能再被旧曲的
    /// 回调污染——尤其 `handleTimeControlStatus` 没有 item 守卫），把 `avPlayer`
    /// 指向 nil，让紧随其后的 teardown 碰不到它，然后按设置的时长把音量分步
    /// 斜坡到 0 再释放。关闭设置或旧曲没在响时什么都不做，行为与之前完全一致。
    private func carryOverPlayerForCrossfade() {
        let configuration = settings.autoMixConfiguration
        guard configuration.mode != .off else { return }
        let plan = transitionPlan
        let fade = plan?.transitionDuration ?? settings.playerCrossfadeSeconds
        let curve = plan?.fadeCurve ?? configuration.fadeCurve
        guard backend == .avPlayer, fade > 0,
              let outgoing = avPlayer,
              outgoing.timeControlStatus == .playing,
              let observer = timeObserver else { return }
        outgoing.removeTimeObserver(observer)
        timeObserver = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        avPlayer = nil
        // 30 步在 1–5 s 的档位上听不出阶梯感。
        let steps = 30
        let interval = fade / Double(steps)
        for step in 1...steps {
            let volume = curve.outgoingVolume(Double(step) / Double(steps))
            DispatchQueue.main.asyncAfter(deadline: .now() + interval * Double(step)) { [weak outgoing] in
                guard let outgoing else { return }
                if step == steps {
                    outgoing.pause()
                    outgoing.volume = 1
                } else {
                    outgoing.volume = volume
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + fade + 0.2) { [weak outgoing] in
            outgoing?.replaceCurrentItem(with: nil)
        }
    }

    /// Gives up on a buffer that never resolves.
    ///
    /// `waitingToPlayAtSpecifiedRate` has no built-in deadline: a CDN that stops
    /// answering leaves the player waiting for ever, and the interface sits on
    /// "缓冲中" with no error and no way out. Fifteen seconds is long enough for
    /// a slow cell connection and short enough that the user is still watching.
    private func startBufferWatchdog() {
        bufferWatchdog?.cancel()
        bufferWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled, let self, self.isBuffering else { return }
            AppLog.log("Buffering timed out after 15s")
            self.bufferWatchdog = nil
            // 慢网先降一档音质重试一次，而不是直接报错。
            if self.currentSong?.source == .online,
               self.onlineQualityRetryCount < 1,
               self.onlineService.currentStreamQualityPreference.lowered != nil {
                let position = self.currentTime
                self.teardownCurrentBackend()
                self.retryOnlineAtLowerQuality(from: position)
                return
            }
            self.teardownCurrentBackend()
            self.isPlaying = false
            self.library.errorPresentation = AppErrorPresentation(
                title: "播放超时",
                message: "这首歌加载太久没有响应，请检查网络后重试。"
            )
        }
    }

    /// 缓冲超时后按当前网络再降一档取流，从断点位置继续。只重试一次。
    private func retryOnlineAtLowerQuality(from position: TimeInterval) {
        guard let song = currentSong, song.source == .online else { return }
        guard let lower = onlineService.currentStreamQualityPreference.lowered else { return }
        onlineQualityRetryCount += 1
        onlineResolveToken += 1
        let token = onlineResolveToken
        isBuffering = true
        AppLog.log(
            "Retrying online stream at lower quality \(lower.title) "
                + "from \(String(format: "%.2f", position))s"
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let resolution = try await self.onlineService.resolveStream(
                    for: song,
                    qualityOverride: lower
                )
                guard token == self.onlineResolveToken, self.currentSong?.id == song.id else { return }
                self.isPreviewOnly = resolution.isPreview
                self.currentStreamQuality = resolution.quality
                self.prepareAVPlayer(
                    url: resolution.url,
                    song: song,
                    startAt: position,
                    autoplay: true,
                    preciseTiming: false
                )
            } catch {
                self.isBuffering = false
                self.isPlaying = false
                self.library.errorPresentation = AppErrorPresentation(
                    title: "播放超时",
                    message: "这首歌加载太久没有响应，请检查网络后重试。"
                )
            }
        }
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
        let wasPlaying = isPlaying
        updateWidgetSnapshot()
        switch status {
        case .playing:
            bufferWatchdog?.cancel()
            bufferWatchdog = nil
            isBuffering = false
            // 心动模式以"这首歌真的开始播了"为信号补队列——此时 currentSong
            // 与队列都已就位，接口慢半拍也不会插到上一首歌的后面。
            startHeartFeelTopUpIfNeeded()
            if !isPlaying || forced {
                isPlaying = true
                syncPlaybackAnchor()
                updateNowPlaying()
            } else {
                syncPlaybackAnchor()
                // isPlaying 可能已被 startPlaybackWithFade 提前置 true；即使
                // 如此也要刷新一次 playbackRate，否则之前 .paused 写入的 0
                // 会留在锁屏/控制中心，显示成"暂停"。
                updateNowPlayingElapsed()
            }
        case .waitingToPlayAtSpecifiedRate:
            // Still "playing" as far as the user is concerned, but no sound yet.
            isBuffering = true
            if !isPlaying {
                isPlaying = true
                updateNowPlaying()
            }
            startBufferWatchdog()
        case .paused:
            bufferWatchdog?.cancel()
            bufferWatchdog = nil
            isBuffering = false
            guard isPlaying || forced else { return }
            isPlaying = false
            playbackAnchorDate = nil
            updateNowPlaying()
        @unknown default:
            break
        }
        if wasPlaying != isPlaying {
            AppLog.log(
                "Playback state → \(isPlaying ? "playing" : "paused") "
                    + "(status=\(status.rawValue), forced=\(forced))"
            )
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
        systemSwitchToken += 1
        verifySystemPlayerSwitched(
            to: item,
            startAt: startTime,
            autoplay: autoplay,
            token: systemSwitchToken
        )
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
        autoplay: Bool,
        token: Int
    ) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // The token is what makes this check belong to *this* request. Without
            // it, a second song started inside the 1.5s window also "did not
            // switch", and the check would build a player from the old item's URL
            // while the interface shows the new song.
            guard let self, self.backend == .systemPlayer, token == self.systemSwitchToken else {
                return
            }
            let current = self.systemPlayer.nowPlayingItem?.persistentID
            guard current != item.persistentID else { return }
            AppLog.log(
                "System player did not switch (wanted \(item.persistentID), got \(current ?? 0)); "
                    + "falling back to AVPlayer"
            )
            guard let song = self.currentSong,
                  song.source == .mediaLibrary,
                  song.mediaLibraryID == String(item.persistentID),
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
        cancelPreciseSwap()
        stopFLACTickTimer()
        flacEngine?.stop()
        flacEngine = nil
        bufferWatchdog?.cancel()
        bufferWatchdog = nil
        isBuffering = false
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

    /// 把快照写进 App Group 供桌面/锁屏小组件读取。
    ///
    /// 内容变化才写（JSON 落盘 5 次/秒不可接受，系统播放器的 0.2 s tick 会
    /// 频繁到达）；封面单独异步导出，拿到字节再回写文件名。
    private func updateWidgetSnapshot(force: Bool = false) {
        if !didLogWidgetGroup {
            didLogWidgetGroup = true
            AppLog.log("Widget App Group: \(WidgetSnapshotStore.groupDiagnostics)")
        }
        let song = currentSong
        let upcoming = upcomingEntries.prefix(5).map {
            WidgetSnapshot.UpcomingSong(
                songID: $0.song.id.uuidString,
                title: $0.song.title,
                artist: $0.song.displayArtist
            )
        }
        let key = "\(song?.id.uuidString ?? "-")|\(isPlaying)|\(queueTitle)|\(upcoming.first?.title ?? "-")"
        // seek 不改变 key，但会重设进度条的起点：强制重写一次快照，
        // 否则锁屏进度条要等到下次切歌/播放状态变化才校准。
        guard force || key != lastWidgetKey else { return }
        lastWidgetKey = key

        // App Group 不可用是无签名直装下小组件空白的根因：必须打进日志，
        // 否则"没写"和"写了读不到"无法区分。containerURL 现在基于可读容器，
        // 不再要求写探针成功——探针失败导致的整段跳过正是之前小组件全空的元凶。
        guard WidgetSnapshotStore.containerURL != nil else {
            AppLog.log("Widget snapshot skipped: no readable App Group (\(WidgetSnapshotStore.groupDiagnostics))")
            return
        }

        var snapshot = WidgetSnapshot()
        snapshot.title = song?.title ?? ""
        snapshot.artist = song?.displayArtist ?? ""
        snapshot.isPlaying = isPlaying
        snapshot.playbackPosition = max(0, currentTime)
        snapshot.playbackDuration = max(0, duration)
        snapshot.queueTitle = queueTitle
        snapshot.upcoming = upcoming
        snapshot.songID = song?.id.uuidString
        // 播放/暂停、队列标题变化也会重写快照。若还是同一首歌，必须把已经
        // 导出好的封面文件名带过来——否则每次写快照都把 artworkFile 清空，
        // 小组件会退回音符占位，看起来就是“封面永远不出现/跟不上切歌”。
        if let previous = WidgetSnapshotStore.read(), previous.songID == snapshot.songID {
            snapshot.artworkFile = previous.artworkFile
            var filesByID: [String: String] = [:]
            for item in previous.upcoming {
                if let file = item.artworkFile { filesByID[item.songID] = file }
            }
            for index in snapshot.upcoming.indices {
                snapshot.upcoming[index].artworkFile = filesByID[snapshot.upcoming[index].songID]
            }
        }
        WidgetSnapshotStore.write(snapshot)
        AppLog.log("Widget snapshot written: '\(snapshot.title)' isPlaying=\(snapshot.isPlaying) upcoming=\(snapshot.upcoming.count)")

        widgetArtworkTask?.cancel()
        guard let song else { return }
        // 在主 actor 上把模型字段取成值：await 之后 SwiftData 可能已失效。
        let artworkData = song.artworkData
        let mediaLibraryID = song.mediaLibraryID
        let onlineArtworkURL = song.onlineArtworkURL
        let songID = song.id.uuidString
        let queueSources: [(id: String, data: Data?, mediaID: String?, url: String?)] = upcomingEntries.prefix(4).map {
            ($0.song.id.uuidString, $0.song.artworkData, $0.song.mediaLibraryID, $0.song.onlineArtworkURL)
        }
        widgetArtworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // decodedArtwork 依次尝试 artworkData → 在线 URL → 系统媒体库。
            // 重装后第一首歌正是媒体库歌曲：artworkData 为空，旧代码只查
            // artworkData/在线 URL，于是直接放弃，封面永久缺失。
            guard let image = await ArtworkImageCache.shared.decodedArtwork(
                artworkData: artworkData,
                mediaLibraryID: mediaLibraryID,
                onlineArtworkURL: onlineArtworkURL.flatMap { URL(string: $0) },
                maxSide: 480
            ), let data = image.pngData() else { return }
            guard !Task.isCancelled else { return }
            // 写入所有可写容器：侧载签名可能给主 App 与扩展签了不同的 group。
            let targets = WidgetSnapshotStore.artworkURLs
            guard !targets.isEmpty else { return }
            for fileURL in targets {
                do {
                    try data.write(to: fileURL, options: .atomic)
                } catch {
                    AppLog.log("Widget artwork write failed: \(error.localizedDescription)")
                }
            }
            AppLog.log("Widget artwork exported for \(songID)")

            // 队列封面（2×4 四行用）：每首歌按 songID 导出一张，先清旧图避免
            // 切歌不断累积 PNG 到共享容器。
            WidgetSnapshotStore.clearQueueArtwork()
            var queueFiles: [String: String] = [:]
            for entry in queueSources where !Task.isCancelled {
                guard let cover = await ArtworkImageCache.shared.decodedArtwork(
                    artworkData: entry.data,
                    mediaLibraryID: entry.mediaID,
                    onlineArtworkURL: entry.url.flatMap { URL(string: $0) },
                    maxSide: 160
                ), let coverData = cover.pngData() else { continue }
                let file = "widget-queue-\(entry.id).png"
                for url in WidgetSnapshotStore.artworkURLs(for: file) {
                    try? coverData.write(to: url, options: .atomic)
                }
                queueFiles[entry.id] = file
            }

            // 回写文件名前确认快照还是这首歌，避免慢 fetch 把旧封面贴给新歌。
            guard var snapshot = WidgetSnapshotStore.read(),
                  snapshot.songID == songID else { return }
            snapshot.artworkFile = WidgetSnapshotStore.artworkFileName
            for index in snapshot.upcoming.indices {
                if let file = queueFiles[snapshot.upcoming[index].songID] {
                    snapshot.upcoming[index].artworkFile = file
                }
            }
            WidgetSnapshotStore.write(snapshot)
        }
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
            isPreviewingSeek = false
            isSeekInFlight = false
            isRebuildingForSeek = false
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

        // 自愈：当前 player 明明在播，但 isPlaying 被旧播放器迟到的 KVO 回调
        // 误置为 false 时，立刻纠正并刷新锁屏速率，避免 App 进度在走而锁屏
        // /控制中心一直显示暂停。
        if avPlayer?.timeControlStatus == .playing, !isPlaying {
            isPlaying = true
            updateNowPlaying()
        }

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
            // Self-heals a queue that moved on while nothing was rendering —
            // background playback advances songs without touching the lyric
            // document, and this is one of the few things still running then.
            ensureLyricsMatchCurrentSong()
            updateLyricIndex()
        }
        updateNowPlayingElapsed()
        updateWidgetSnapshot()
        maybeTriggerCrossfade(at: seconds)
        checkPlaybackEnd(at: seconds)
    }

    /// 交叉淡入淡出的提前切歌判定。
    ///
    /// 进入歌曲收尾的淡出窗口（`duration - seconds <= fade`）且有下一首可切时，
    /// 立刻走 `next()`：旧播放器在 `prepareAVPlayer` 里被搬去做淡出，新曲同时
    /// 淡入，两段声音重叠。没有下一首（队列末尾、无循环）就不提前切，让原曲
    /// 自然播完——静默切歌只会显得像跳针。
    private func maybeTriggerCrossfade(at seconds: TimeInterval) {
        let configuration = settings.autoMixConfiguration
        guard configuration.mode != .off else { return }
        guard backend == .avPlayer, duration > 0, seconds.isFinite else { return }
        let plan: AutoMixPlan?
        if let autoMixPlan {
            plan = autoMixPlan
        } else {
            plan = AutoMixPlanner.plan(
                configuration: configuration,
                outgoingDuration: duration,
                incomingAnalysis: nil,
                outgoingAnalysis: nil
            )
        }
        guard let plan else { return }
        let lead = max(0.5, min(plan.outgoingLeadTime, max(0.5, duration - 1)))
        // 滑回窗口之外（往回 seek）时重新武装，允许下一次进入窗口再触发。
        if seconds < duration - lead - 0.5 {
            crossfadeTriggered = false
            return
        }
        guard !crossfadeTriggered, isPlaying else { return }
        // 睡眠定时"播完这首停止"的意图优先：提前切歌会把它清掉。
        guard !stopAfterCurrentTrack else { return }
        guard duration - seconds <= lead else { return }
        guard resolvedNextIndex() != nil else { return }
        crossfadeTriggered = true
        transitionPlan = plan
        pendingAutoMixTransition = true
        pendingAutoMixStartOffset = plan.incomingStartOffset > 0 ? plan.incomingStartOffset : nil
        AppLog.log(
            "AutoMix: advancing \(String(format: "%.1f", max(0, duration - seconds)))s before track end "
                + "(lead=\(String(format: "%.2f", lead))s, smart=\(plan.isSmart), "
                + "incomingOffset=\(String(format: "%.2f", plan.incomingStartOffset))s)"
        )
        next()
    }

    /// Last resort for a preview flag that outlived its gesture.
    ///
    /// While scrubbing, `currentTime` is the finger's position and the audio keeps
    /// playing underneath, so the reported position and the previewed one drift
    /// apart — by design, and only until the finger lifts. An active gesture is
    /// therefore left alone. Once a gesture has stopped reporting changes for long
    /// enough that no touch-up can still be waiting, the preview is stale and the
    /// audio position wins. This keeps a lost touch-up from leaving the lyrics
    /// frozen for the rest of the song.
    private func healStuckPreviewIfNeeded(reported: TimeInterval) {
        guard isPreviewingSeek, !isSeekInFlight, seekTarget == nil else { return }
        guard reported.isFinite else { return }
        guard abs(reported - currentTime) > 3 else { return }
        if isScrubGestureActive {
            // The finger is (still) on the bar, so this drift is the preview
            // itself. Only a gesture that has stopped reporting changes for far
            // longer than any real hold is treated as one whose touch-up was
            // lost, so a dropped gesture still recovers eventually.
            let idle = ProcessInfo.processInfo.systemUptime - lastPreviewActivity
            guard idle > Self.scrubGestureIdleLimit else { return }
            AppLog.log(
                "Scrub gesture expired after \(String(format: "%.1f", idle))s without movement"
            )
            isScrubGestureActive = false
        }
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
            // Self-heals a queue that moved on while nothing was rendering —
            // background playback advances songs without touching the lyric
            // document, and this is one of the few things still running then.
            ensureLyricsMatchCurrentSong()
            updateLyricIndex()
        }
        updateNowPlayingElapsed()
        updateWidgetSnapshot()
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
        // Reset the lyric state explicitly: `updateLyricIndex()` returns early
        // when both songs have no lyrics, and the whole payload then kept showing
        // the previous track on the lock screen.
        lyricsDocument = .empty
        lyricsState = .loading
        lyricsSongID = nil
        currentLyricIndex = nil
        syncPlaybackAnchor()
        updateNowPlaying()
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
        // The window `duration - 0.6` covers about three ticks of the 0.2s timer,
        // so the old code counted the same ending up to three times. One count per
        // song ending, the same rule the AVPlayer path uses.
        if let last = lastSystemEndHandled,
           last.songID == song.id,
           Date().timeIntervalSince(last.at) < 5 {
            return
        }
        lastSystemEndHandled = (song.id, Date())
        library.updatePlaybackState(for: song, completed: true)
        switch repeatMode {
        case .one:
            systemPlayer.currentPlaybackTime = 0
            currentTime = 0
            syncPlaybackAnchor()
            updateLyricIndex()
            positionRevision += 1
        case .off, .all:
            break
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

        // The sleep timer fired mid-song: this natural ending is the stop it
        // was waiting for. Checked before repeat-one so the timer still wins.
        if stopAfterCurrentTrack {
            stopAfterCurrentTrack = false
            AppLog.log("Track ended; sleep timer stops playback now")
            pause(recordPlayed: false)
            return
        }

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
                    self.startPlaybackWithFade(crossfadeFadeIn: true)
                }
            }
        case .systemPlayer:
            systemPlayer.currentPlaybackTime = 0
            systemPlayer.play()
            isPlaying = true
            syncPlaybackAnchor()
        case .flacStream:
            flacEngine?.seek(to: 0, autoplay: true)
            isPlaying = true
            currentTime = 0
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

    /// The next index, in every mode that is left.
    ///
    /// Random is "shuffled once, then walked in order" — the shuffle lives in
    /// `orderedQueue`, not here. That is why this is a single rule now: the old
    /// 真随机 branch that redrew a random index on every call is gone, and with
    /// it the only place a mode could disagree with the queue the panel shows.
    private func computeNextIndex() -> Int? {
        guard !queue.isEmpty, let currentIndex else { return nil }
        if queue.count == 1 {
            return repeatMode == .off ? nil : 0
        }
        if currentIndex + 1 < queue.count {
            return currentIndex + 1
        }
        return repeatMode == .off ? nil : 0
    }

    private func computePreviousIndex() -> Int? {
        guard !queue.isEmpty, let currentIndex else { return nil }
        if queue.count == 1 {
            return repeatMode == .off ? nil : 0
        }
        if currentIndex > 0 {
            return currentIndex - 1
        }
        return repeatMode == .off ? nil : queue.count - 1
    }

    private func orderedQueue(from songs: [Song], keepingFirst song: Song) -> [Song] {
        // 心动和顺序一样保持列表原序：心动的"随机感"来自随后随机插入的相似
        // 歌，而不是对用户挑好的队列整体洗牌。
        guard playbackMode == .random else {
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
        // The lock-screen / Now Playing info is not visible while a finger is on
        // the bar, so publishing it on every preview tick only adds work to the
        // main thread mid-gesture. `seek` updates it once the drop is settled.
        if !isScrubGestureActive {
            updateNowPlaying()
        }
    }

    private func syncPlaybackAnchor(at date: Date = Date()) {
        playbackAnchorTime = currentTime
        playbackAnchorDate = date
    }

    /// Manual lyrics refresh for the "暂无歌词" state.
    ///
    /// The automatic load is tried once per song, and its online miss is cached
    /// for the session — a failure locked the song into "no lyrics" until the
    /// app restarted. This drops every cached answer for the song (the lyrics
    /// service's, the online fetch's cache and miss included) and runs the full
    /// load again, so both sources are genuinely re-asked.
    func reloadLyrics() {
        guard let song = currentSong else { return }
        let songID = song.id
        lyricsDocument = .empty
        lyricsState = .loading
        lyricsSongID = nil
        lyricsService.invalidate(songID: songID)
        onlineService.clearLyricsCache(for: song)
        ensureLyricsLoaded(for: song, force: true)
    }

    /// Starts the lyric load for a song unless the same song is already being
    /// loaded.
    ///
    /// One entry point for every trigger — a song change, a manual reload, the
    /// per-tick ownership check, the foreground resync — so none of them can
    /// spawn a second fetch for a track whose first answer is still on its way.
    /// A duplicate fetch is not merely wasteful: for an online song it is a
    /// second network round trip fired at the exact moment the stream is also
    /// being resolved.
    private func ensureLyricsLoaded(for song: Song, force: Bool = false) {
        let songID = song.id
        guard force || (lyricsSongID != songID && lyricsLoadSongID != songID) else { return }
        // Stamped before the task starts: the task body runs a runloop turn
        // later, and a tick landing in between would otherwise not see it.
        lyricsLoadSongID = songID
        Task { @MainActor [weak self] in
            await self?.loadLyrics(for: song)
        }
    }

    /// Puts the lyric state back on the song that is actually playing.
    ///
    /// This is the fix for the bar showing the previous track's line after a
    /// queue that advanced in the background: the highlight is moved by the
    /// 0.2 s observer and by nothing else, so whatever was on screen when the
    /// app went away stayed there. Ownership is checked here, the stale document
    /// is dropped rather than displayed, and the load is requested if it never
    /// finished.
    private func resyncLyricsForCurrentSong(reload: Bool) {
        guard let song = currentSong else { return }
        let songID = song.id
        let stale = lyricsSongID != songID
        if stale {
            lyricsDocument = .empty
            currentLyricIndex = nil
            lyricsState = .loading
            lyricsOffset = storedLyricsOffset(for: songID)
        }
        updateLyricIndex()
        positionRevision += 1
        if stale || reload {
            ensureLyricsLoaded(for: song, force: true)
        }
    }

    /// Cheap per-tick version of the check above, without the reload.
    ///
    /// Runs on every position update while the app is awake — including during
    /// background playback, where nothing is rendering but the queue keeps
    /// moving. Keeping it here means the bar is already correct on the first
    /// frame after the app returns, instead of catching up a second later.
    private func ensureLyricsMatchCurrentSong() {
        guard let song = currentSong else { return }
        guard lyricsSongID != song.id else { return }
        guard lyricsLoadSongID != song.id else { return }
        lyricsDocument = .empty
        currentLyricIndex = nil
        lyricsState = .loading
        lyricsOffset = storedLyricsOffset(for: song.id)
        ensureLyricsLoaded(for: song)
    }

    private func loadLyrics(for song: Song) async {
        // The model is only read here, on the main actor. Everything after the
        // first `await` compares and uses these values: a `@Model` that SwiftData
        // invalidated mid-load (a save from the tag sweep, a background merge)
        // would fault on the next property access.
        let songID = song.id
        let songDuration = song.duration
        // Marked here too, not only by the caller: `loadLyrics` is also entered
        // from paths that predate `ensureLyricsLoaded`, and an unmarked load
        // would let the per-tick check start a second one.
        lyricsLoadSongID = songID
        defer {
            if lyricsLoadSongID == songID { lyricsLoadSongID = nil }
        }
        var document = await lyricsService.lyrics(for: song)
        // An online song has no file, so every local source is empty by
        // definition. Asking the provider (and then lrclib) is the only source
        // left, and it is worth a network round trip before telling the user
        // there are no lyrics.
        if document.lines.isEmpty, song.source == .online {
            if let fetched = await fetchOnlineLyrics(for: song) {
                document = fetched
            }
        }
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
        lyricsSongID = songID
        updateLyricIndex()
        updateNowPlaying()
    }

    /// Fetches lyrics for a song that owns no local file.
    ///
    /// The result is written through `attachExternalLyrics`, which stores it as
    /// an ordinary `.lrc` bound to the song. That means the next launch reads it
    /// off disk instead of the network, and the per-song lyrics offset keeps
    /// working exactly as it does for imported files.
    private func fetchOnlineLyrics(for song: Song) async -> LyricsDocument? {
        let songID = song.id
        let songDuration = song.duration
        guard let payload = await onlineService.lyrics(for: song) else { return nil }
        guard currentSong?.id == songID else { return nil }
        // The provider returns the original and the translation as two separate
        // bodies. The parser groups lines by timestamp rather than by position,
        // so concatenating the two is enough for a translated line to be paired
        // with the line it belongs to.
        let merged = [payload.lrc, payload.translation]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !merged.isEmpty else { return nil }
        try? lyricsService.attachExternalLyrics(merged, to: song)
        AppLog.log("Online lyrics fetched for \(song.title), chars=\(merged.count)")
        return LyricsParser.parse(merged, duration: songDuration)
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

    /// 动态封面缓存就绪后刷新锁屏 payload。
    /// 签名里包含动态封面可用状态，未变化时空转，不会额外重建。
    func refreshNowPlayingMotionCover() {
        updateNowPlaying()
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
            // Not degradable. With an ambient category the app is silent while the
            // ring/silent switch is on and dies as soon as it goes to background,
            // yet the interface would keep claiming it is playing.
            do {
                try session.setCategory(.playback, mode: .default, options: [])
            } catch {
                AppLog.log("AVAudioSession setCategory failed: \(error.localizedDescription)")
                throw AudioPlayerError.sessionActivationFailed(error)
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
            // 播放器本身也要停：只改标志会遇到“被通知中断、实际仍出声”的
            // 情况，内部状态与系统播放状态从此长期相反。
            avPlayer?.pause()
            isPlaying = false
            playbackAnchorDate = nil
            AppLog.log(
                "AVAudioSession interruption began (wasPlaying=\(wasPlayingBeforeInterruption))"
            )
            updateNowPlaying()
        } else if type == .ended {
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            let shouldResume = wasPlayingBeforeInterruption
            wasPlayingBeforeInterruption = false
            AppLog.log(
                "AVAudioSession interruption ended "
                    + "(shouldResume=\(options.contains(.shouldResume)), wasPlaying=\(shouldResume))"
            )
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
