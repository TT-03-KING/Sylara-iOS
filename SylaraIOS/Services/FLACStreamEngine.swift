import AVFoundation
import Foundation
import FLACCore

/// 在线 FLAC 精确播放引擎（网易云 CDN + libFLAC + AVAudioEngine）。
///
/// ## 设计依据（全部为官方 API 契约）
/// - Xiph libFLAC 1.5.0：`FLAC__stream_decoder_seek_absolute(decoder, sample)`
///   保证「seek 到精确 sample，此后第一次 write_callback 收到从该 sample 开始的
///   （可能不完整的）块」；提供 seek_callback 时必须同时提供 tell/length/eof。
///   STREAMINFO 与 SEEKTABLE 总由解码器内部解析使用。
/// - Apple AVAudioPlayerNode：`scheduleBuffer(_:at:options:completionHandler:)`
///   在 `when = nil`、节点未播放时从 sample time 0 顺序排入；`stop()` 清空所有
///   已调度缓冲并把播放器时间线归零；`playerTime(forNodeTime:)` 给出采样级播放头。
///
/// ## 避坑要点（对照旧版三个运行时问题）
/// 1. 前几秒无声：先攒够 `primeChunks` 块 PCM 排入 playerNode，再调 `play()`。
/// 2. 拖动崩溃：解码器全部操作只在 `decodeQueue` 串行执行；无 semaphore 跨
///    seek 边界（有界计数 + 主线程消费后唤醒），主线程只 `playerNode.stop()`，
///    过期块按 generation 丢弃；clientData 用 passRetained + 配对 release。
/// 3. seek 不准：只用 `seek_absolute`，不手工算 seekpoint/discard；播放头基准
///    取第一块实际发出 PCM 的绝对 sample 号，歌词与声音永不漂移。
/// 4. 失败不自愈：数据源 206 探测 + Range 重试 + 部分读；CDN 不支持 Range 或
///    流损坏时由 onError 交由上层走「下载进 1GB 缓存后本地精确起播」。
final class FLACStreamEngine {
    static func isSupportedURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "flac"
    }

    private static let chunkSeconds: Double = 0.2
    private static let maxBufferedChunks = 6
    private static let primeChunks = 2

    // 音频管线（MainActor）
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var pcmFormat: AVAudioFormat?
    private var engineStarted = false

    // 解码器（全部只在 decodeQueue 上操作）
    private let decodeQueue = DispatchQueue(label: "sylara.flac.decode", qos: .userInitiated)
    private let source: FLACRemoteSource
    private var decoder: UnsafeMutablePointer<FLAC__StreamDecoder>?
    private var clientOpaque: UnsafeMutableRawPointer?

    /// 跨线程共享状态，全部由 stateLock 保护。
    private let stateLock = NSLock()
    private var cursorByteOffset: UInt64 = 0
    private var decodeSampleRate: Int = 0
    private var pendingSeekSample: Int64?
    private var seekGeneration = 0
    /// seek_absolute 内部会同步调用 write_callback 丢弃差值样本；期间不得
    /// emit 可播放块，否则旧样本号抢先成为新一代 baseEmittedSample，时钟错位。
    private var seekingInProgress = false
    private var inFlightChunks = 0
    private var nextSampleToEmit: Int64 = 0
    private var decodeFinished = false
    private var decodeFailed = false
    private var decodeLoopRunning = false
    private var stopped = false

    // MainActor 播放状态
    private(set) var isPlaying = false
    private(set) var isPrepared = false
    private(set) var sampleRate: Int = 0
    private(set) var channels: Int = 0
    private(set) var totalSamples: UInt64 = 0
    private var baseEmittedSample: Int64 = 0
    private var lastKnownSeconds: TimeInterval = 0
    /// seek 后新位置 PCM 尚未攒够：旧音频继续播放，时钟暂报目标位置。
    private var awaitingSwap = false
    /// 待切换的新一代 PCM（首帧绝对样本号一并记录）。
    private var stagedChunks: [(AVAudioPCMBuffer, Int64)] = []
    private var pendingAutoplay = false
    private var scheduledInGeneration = 0
    private var didReportEnd = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    /// 采样级精确的当前播放位置（秒）。
    var currentTime: TimeInterval { readPositionSeconds() }

    var onEnded: (() -> Void)?
    var onError: ((String) -> Void)?

    private enum FLACConstant {
        static let readContinue = FLAC__StreamDecoderReadStatus(rawValue: 0)
        static let readEndOfStream = FLAC__StreamDecoderReadStatus(rawValue: 1)
        static let readAborted = FLAC__StreamDecoderReadStatus(rawValue: 2)
        static let writeContinue = FLAC__StreamDecoderWriteStatus(rawValue: 0)
        static let writeAbort = FLAC__StreamDecoderWriteStatus(rawValue: 1)
        static let initOK = FLAC__StreamDecoderInitStatus(rawValue: 0)
        static let stateEndOfStream = FLAC__StreamDecoderState(rawValue: 4)
    }

    init(url: URL) {
        self.source = FLACRemoteSource(url: url)
    }

    deinit {
        // clientOpaque 由 stop() 配对释放；若异常路径未走 stop，在此补释放，
        // 避免 passRetained 泄漏（decoder 已销毁时回调不可能再进来）。
        stateLock.lock()
        let opaqueToRelease = clientOpaque
        clientOpaque = nil
        stateLock.unlock()
        if let opaqueToRelease {
            Unmanaged<FLACStreamEngine>.fromOpaque(opaqueToRelease).release()
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - 准备

    func prepare(completion: @escaping (Result<Void, Error>) -> Void) {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.source.open()
                guard let info = self.source.streamInfo else {
                    throw FLACEngineError.noStreamInfo
                }
                let decoder = FLAC__stream_decoder_new()
                guard let decoder else {
                    throw FLACEngineError.decode("decoder 分配失败")
                }
                // passRetained 钉住引擎直到 decoder 销毁（C 回调生命周期安全）。
                let clientOpaque = Unmanaged.passRetained(self).toOpaque()
                self.stateLock.lock()
                self.clientOpaque = clientOpaque
                self.cursorByteOffset = info.audioDataOffset
                self.decodeSampleRate = info.sampleRate
                self.stateLock.unlock()
                // 只响应 STREAMINFO；SEEKTABLE 由 libFLAC 内部自动使用。
                FLAC__stream_decoder_set_metadata_ignore_all(decoder)
                FLAC__stream_decoder_set_metadata_respond(
                    decoder,
                    FLAC__MetadataType(rawValue: 0)
                )
                let status = FLAC__stream_decoder_init_stream(
                    decoder,
                    { _, buffer, bytes, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            bytes?.pointee = 0
                            return FLACConstant.readAborted
                        }
                        return engine.readCallback(into: buffer, requested: bytes)
                    },
                    { _, offset, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            return FLAC__StreamDecoderSeekStatus(rawValue: 1)
                        }
                        return engine.seekCallback(to: offset)
                    },
                    { _, offset, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            return FLAC__StreamDecoderTellStatus(rawValue: 1)
                        }
                        return engine.tellCallback(into: offset)
                    },
                    { _, length, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            return FLAC__StreamDecoderLengthStatus(rawValue: 1)
                        }
                        return engine.lengthCallback(into: length)
                    },
                    { _, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else { return 0 }
                        return engine.eofCallback()
                    },
                    { _, frame, buffers, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            return FLACConstant.writeAbort
                        }
                        return engine.writeCallback(frame: frame, buffers: buffers)
                    },
                    nil,
                    { _, status, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else { return }
                        engine.reportDecoderError(status)
                    },
                    clientOpaque
                )
                guard status == FLACConstant.initOK else {
                    FLAC__stream_decoder_delete(decoder)
                    Unmanaged<FLACStreamEngine>.fromOpaque(clientOpaque).release()
                    self.stateLock.lock()
                    self.clientOpaque = nil
                    self.stateLock.unlock()
                    throw FLACEngineError.decode("init_stream 失败：\(status.rawValue)")
                }
                self.decoder = decoder
                DispatchQueue.main.async {
                    self.sampleRate = info.sampleRate
                    self.channels = info.channels
                    self.totalSamples = info.totalSamples
                    let format = AVAudioFormat(
                        standardFormatWithSampleRate: Double(info.sampleRate),
                        channels: AVAudioChannelCount(info.channels)
                    )
                    self.pcmFormat = format
                    self.audioEngine.attach(self.playerNode)
                    if let format {
                        self.audioEngine.connect(
                            self.playerNode,
                            to: self.audioEngine.mainMixerNode,
                            format: format
                        )
                    }
                    self.audioEngine.prepare()
                    self.isPrepared = true
                    self.installSessionObservers()
                    AppLog.log(
                        "FLAC engine ready: \(info.sampleRate)Hz \(info.channels)ch "
                            + "\(info.bitDepth)bit \(info.totalSamples) samples, "
                            + "seektable=\(self.source.seekPoints.count) points"
                    )
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async {
                    AppLog.log("FLAC engine prepare failed: \(error.localizedDescription)")
                    completion(.failure(error))
                }
            }
        }
    }

    /// 从指定秒开始播放（起播也是一次精确 seek + 预攒 PCM）。
    func start(at seconds: TimeInterval, autoplay: Bool) {
        seek(to: seconds, autoplay: autoplay)
    }

    func play() {
        guard isPrepared, !decodeFailedValue() else { return }
        startAudioEngineIfNeeded()
        playerNode.play()
        isPlaying = true
        didReportEnd = false
        resumeDecodeLoopIfNeeded()
    }

    func pause() {
        guard isPlaying else { return }
        lastKnownSeconds = readPositionSeconds()
        playerNode.pause()
        isPlaying = false
    }

    /// 采样级精确 seek：libFLAC `seek_absolute` + 攒够新位置 PCM 后原子切换。
    ///
    /// 关键：不在此刻调用 `playerNode.stop()`。旧音频继续播到切换瞬间，
    /// 避免「Range 请求 + 解码」期间出现静音断档（拖动后卡顿一下）。
    func seek(to seconds: TimeInterval, autoplay: Bool) {
        guard isPrepared, sampleRate > 0, pcmFormat != nil else { return }
        let total = Double(totalSamples) / Double(sampleRate)
        let clamped = min(max(0, seconds), max(total, 0))
        let targetSample = Int64(clamped * Double(sampleRate))
        discardStagedChunks()
        stateLock.lock()
        seekGeneration += 1
        pendingSeekSample = targetSample
        inFlightChunks = 0
        decodeFinished = false
        stateLock.unlock()
        didReportEnd = false
        awaitingSwap = true
        lastKnownSeconds = clamped
        scheduledInGeneration = 0
        pendingAutoplay = autoplay
        if autoplay {
            startAudioEngineIfNeeded()
        }
        resumeDecodeLoopIfNeeded()
    }

    /// 拆除：停音频、标记停止、在 decodeQueue 销毁 decoder 并配对 release。
    func stop() {
        discardStagedChunks()
        awaitingSwap = false
        stateLock.lock()
        stopped = true
        seekGeneration += 1
        pendingSeekSample = nil
        inFlightChunks = 0
        let decoder = self.decoder
        self.decoder = nil
        let opaque = clientOpaque
        clientOpaque = nil
        stateLock.unlock()
        isPlaying = false
        isPrepared = false
        didReportEnd = true
        playerNode.stop()
        if engineStarted {
            audioEngine.stop()
            engineStarted = false
        }
        if let decoder {
            decodeQueue.async {
                FLAC__stream_decoder_finish(decoder)
                FLAC__stream_decoder_delete(decoder)
                if let opaque {
                    Unmanaged<FLACStreamEngine>.fromOpaque(opaque).release()
                }
            }
        } else if let opaque {
            Unmanaged<FLACStreamEngine>.fromOpaque(opaque).release()
        }
    }

    // MARK: - 播放头与队列调度

    private func readPositionSeconds() -> TimeInterval {
        guard isPrepared, sampleRate > 0 else { return lastKnownSeconds }
        if awaitingSwap { return lastKnownSeconds }
        if isPlaying, engineStarted, audioEngine.isRunning,
           let nodeTime = playerNode.lastRenderTime,
           let time = playerNode.playerTime(forNodeTime: nodeTime),
           time.sampleTime >= 0 {
            let seconds = Double(baseEmittedSample + Int64(time.sampleTime)) / Double(sampleRate)
            let total = Double(totalSamples) / Double(sampleRate)
            let clamped = min(max(0, seconds), max(total, 0))
            lastKnownSeconds = clamped
            return clamped
        }
        return lastKnownSeconds
    }

    private func resumeDecodeLoopIfNeeded() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            guard !self.decodeLoopRunning else { return }
            self.decodeLoopRunning = true
            self.decodeLoop()
            self.decodeLoopRunning = false
        }
    }

    /// 只在 decodeQueue 运行；满缓冲时直接返回，主线程消费后唤醒，无阻塞 semaphore。
    private func decodeLoop() {
        while true {
            stateLock.lock()
            let stop = stopped || decodeFinished || decodeFailed
            let buffered = inFlightChunks
            let seek = pendingSeekSample
            let decoder = self.decoder
            stateLock.unlock()
            if stop || buffered >= Self.maxBufferedChunks { return }
            guard let decoder else { return }

            if let seek {
                stateLock.lock()
                pendingSeekSample = nil
                stateLock.unlock()
                stateLock.lock()
                seekingInProgress = true
                stateLock.unlock()
                let ok = FLAC__stream_decoder_seek_absolute(decoder, UInt64(max(0, seek)))
                stateLock.lock()
                seekingInProgress = false
                stateLock.unlock()
                if ok == 0 {
                    stateLock.lock()
                    decodeFailed = true
                    stateLock.unlock()
                    AppLog.log("FLAC seek_absolute failed at sample \(seek)")
                    DispatchQueue.main.async { [weak self] in
                        self?.onError?("FLAC 精确定位失败")
                    }
                    return
                }
                stateLock.lock()
                nextSampleToEmit = seek
                stateLock.unlock()
                AppLog.log("FLAC seek_absolute -> \(seek) samples")
            }

            let ok = FLAC__stream_decoder_process_single(decoder)
            if ok == 0 {
                let state = FLAC__stream_decoder_get_state(decoder)
                stateLock.lock()
                let isStopped = stopped
                stateLock.unlock()
                if isStopped { return }
                if state == FLACConstant.stateEndOfStream {
                    stateLock.lock()
                    decodeFinished = true
                    stateLock.unlock()
                    AppLog.log("FLAC decode reached end of stream")
                    DispatchQueue.main.async { [weak self] in
                        self?.checkPlaybackEnd()
                    }
                } else {
                    stateLock.lock()
                    decodeFailed = true
                    stateLock.unlock()
                    let description = String(
                        cString: FLAC__stream_decoder_get_resolved_state_string(decoder)
                    )
                    AppLog.log("FLAC decode failed: \(description)")
                    DispatchQueue.main.async { [weak self] in
                        self?.onError?("FLAC 解码终止：\(description)")
                    }
                }
                return
            }
        }
    }

    // MARK: - libFLAC 回调（全部在 decodeQueue 执行）

    private func readCallback(
        into buffer: UnsafeMutablePointer<FLAC__byte>?,
        requested: UnsafeMutablePointer<Int>?
    ) -> FLAC__StreamDecoderReadStatus {
        guard let buffer, let requested else { return FLACConstant.readAborted }
        let want = min(requested.pointee, 65_536)
        guard want > 0 else {
            requested.pointee = 0
            return FLACConstant.readContinue
        }
        do {
            stateLock.lock()
            let offset = cursorByteOffset
            stateLock.unlock()
            let data = try source.readBytes(offset: offset, length: want)
            stateLock.lock()
            cursorByteOffset += UInt64(data.count)
            stateLock.unlock()
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(buffer, base, data.count)
                }
            }
            requested.pointee = data.count
            // 仅在「已处于流尾且读到 0 字节」时返回 END_OF_STREAM。
            if data.isEmpty {
                return FLACConstant.readEndOfStream
            }
            return FLACConstant.readContinue
        } catch {
            stateLock.lock()
            decodeFailed = true
            stateLock.unlock()
            requested.pointee = 0
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            AppLog.log("FLAC read error: \(message)")
            DispatchQueue.main.async { [weak self] in
                self?.onError?(message)
            }
            return FLACConstant.readAborted
        }
    }

    private func seekCallback(to offset: UInt64) -> FLAC__StreamDecoderSeekStatus {
        stateLock.lock()
        cursorByteOffset = offset
        stateLock.unlock()
        source.resetWindow(to: offset)
        return FLAC__StreamDecoderSeekStatus(rawValue: 0)
    }

    private func tellCallback(into offset: UnsafeMutablePointer<UInt64>?) -> FLAC__StreamDecoderTellStatus {
        guard let offset else { return FLAC__StreamDecoderTellStatus(rawValue: 1) }
        stateLock.lock()
        offset.pointee = cursorByteOffset
        stateLock.unlock()
        return FLAC__StreamDecoderTellStatus(rawValue: 0)
    }

    private func lengthCallback(into length: UnsafeMutablePointer<UInt64>?) -> FLAC__StreamDecoderLengthStatus {
        guard let length else { return FLAC__StreamDecoderLengthStatus(rawValue: 1) }
        length.pointee = UInt64(max(source.fileSize, 0))
        return FLAC__StreamDecoderLengthStatus(rawValue: 0)
    }

    /// libFLAC 的 `FLAC__bool` 是 Int32，不是 Swift Bool。
    private func eofCallback() -> FLAC__bool {
        stateLock.lock()
        let offset = cursorByteOffset
        stateLock.unlock()
        return offset >= UInt64(max(source.fileSize, 0)) ? 1 : 0
    }

    private func writeCallback(
        frame: UnsafePointer<FLAC__Frame>?,
        buffers: UnsafePointer<UnsafePointer<FLAC__int32>?>?
    ) -> FLAC__StreamDecoderWriteStatus {
        guard let frame, let buffers else { return FLACConstant.writeAbort }
        let header = frame.pointee.header
        let blocksize = Int(header.blocksize)
        let frameChannels = Int(header.channels)
        guard blocksize > 0, frameChannels > 0, pcmFormat != nil else {
            return FLACConstant.writeContinue
        }
        // seek_absolute 内部的差值丢弃回调：只让 libFLAC 完成定位，不 emit 播放块。
        stateLock.lock()
        let seeking = seekingInProgress
        stateLock.unlock()
        if seeking { return FLACConstant.writeContinue }
        let scale = Float(Int64(1) << Int(max(1, Int(header.bits_per_sample)) - 1))
        stateLock.lock()
        let rate = decodeSampleRate
        stateLock.unlock()
        let chunkFrames = Int(Double(rate) * Self.chunkSeconds)
        var staging: [[Float32]] = []
        var index = 0
        while index < blocksize {
            stateLock.lock()
            let stop = stopped || decodeFinished || decodeFailed
            stateLock.unlock()
            if stop { return FLACConstant.writeContinue }
            let take = min(max(chunkFrames - (staging.first?.count ?? 0), 1), blocksize - index)
            if staging.isEmpty {
                staging = (0..<frameChannels).map { _ in [] }
            }
            for channel in 0..<frameChannels {
                if let samples = buffers[channel] {
                    for i in index..<(index + take) {
                        staging[channel].append(Float32(samples[i]) / scale)
                    }
                } else {
                    staging[channel].append(contentsOf: [Float32](repeating: 0, count: take))
                }
            }
            index += take
            if staging[0].count >= chunkFrames {
                emitChunk(staging)
                staging = []
            }
        }
        if let first = staging.first, !first.isEmpty {
            emitChunk(staging)
        }
        return FLACConstant.writeContinue
    }

    /// 把一块 PCM 交给 MainActor 顺序调度；generation 不匹配的旧块直接丢弃。
    private func emitChunk(_ planes: [[Float32]]) {
        guard let format = pcmFormat, let first = planes.first, !first.isEmpty else { return }
        let frames = first.count
        stateLock.lock()
        let chunkFirstSample = nextSampleToEmit
        nextSampleToEmit += Int64(frames)
        inFlightChunks += 1
        let generation = seekGeneration
        let shouldStop = stopped || decodeFailed
        stateLock.unlock()
        if shouldStop {
            releaseChunk()
            return
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        guard let buffer else {
            releaseChunk()
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<min(Int(format.channelCount), planes.count) {
            planes[channel].withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    buffer.floatChannelData?[channel].update(from: base, count: frames)
                }
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let current = self.currentGeneration()
            if generation != current {
                self.releaseChunk()
                return
            }
            if self.awaitingSwap {
                // 旧音频继续响，新位置 PCM 暂存；攒够后一次性原子切换。
                self.stagedChunks.append((buffer, chunkFirstSample))
                if self.stagedChunks.count >= Self.primeChunks {
                    self.commitStagedSwap()
                }
                return
            }
            if self.scheduledInGeneration == 0 {
                self.baseEmittedSample = chunkFirstSample
            }
            self.scheduledInGeneration += 1
            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.releaseChunk()
                    self.checkPlaybackEnd()
                }
            }
        }
    }

    /// 攒够新位置 PCM 后：停旧音频 → 排入新块 → 恢复播放，一次性完成。
    private func commitStagedSwap() {
        guard !stagedChunks.isEmpty else { return }
        let chunks = stagedChunks
        stagedChunks = []
        let shouldPlay = pendingAutoplay
        pendingAutoplay = false
        awaitingSwap = false
        // 旧音频一直响到这里才停，切换期间没有网络/解码造成的静音洞。
        playerNode.stop()
        baseEmittedSample = chunks.first?.1 ?? 0
        scheduledInGeneration = chunks.count
        for (buffer, _) in chunks {
            playerNode.scheduleBuffer(buffer) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.releaseChunk()
                    self.checkPlaybackEnd()
                }
            }
        }
        if shouldPlay {
            startAudioEngineIfNeeded()
            playerNode.play()
            isPlaying = true
        } else {
            playerNode.pause()
            isPlaying = false
        }
        AppLog.log("FLAC engine swapped seamlessly at \(String(format: "%.2f", lastKnownSeconds))s")
    }

    /// 丢弃未提交的新一代暂存块（用户连续拖动 / stop 时调用）。
    private func discardStagedChunks() {
        for _ in stagedChunks {
            releaseChunk()
        }
        stagedChunks = []
    }

    private func releaseChunk() {
        stateLock.lock()
        inFlightChunks = max(0, inFlightChunks - 1)
        stateLock.unlock()
        resumeDecodeLoopIfNeeded()
    }

    private func checkPlaybackEnd() {
        guard !didReportEnd, decodeFinishedValue(), chunkCountValue() <= 0 else { return }
        let played = readPositionSeconds()
        let total = Double(totalSamples) / Double(max(sampleRate, 1))
        guard total > 0, played >= total - 0.25 else { return }
        didReportEnd = true
        isPlaying = false
        AppLog.log("FLAC engine reached track end at \(String(format: "%.2f", played))s")
        onEnded?()
    }

    private func currentGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return seekGeneration
    }

    private func chunkCountValue() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return inFlightChunks
    }

    private func decodeFinishedValue() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodeFinished
    }

    private func decodeFailedValue() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodeFailed
    }

    private func startAudioEngineIfNeeded() {
        guard !engineStarted else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            try audioEngine.start()
            engineStarted = true
        } catch {
            AppLog.log("FLAC AVAudioEngine start failed: \(error.localizedDescription)")
            onError?(error.localizedDescription)
        }
    }

    private func reportDecoderError(_ status: FLAC__StreamDecoderErrorStatus) {
        AppLog.log("FLAC decoder error status=\(status.rawValue)")
    }

    private nonisolated static func engine(from client: UnsafeMutableRawPointer?) -> FLACStreamEngine? {
        guard let client else { return nil }
        return Unmanaged<FLACStreamEngine>.fromOpaque(client).takeUnretainedValue()
    }

    // MARK: - 会话观察

    private func installSessionObservers() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard let typeValue,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                if type == .began, self.isPlaying {
                    AppLog.log("FLAC engine paused by audio session interruption")
                    self.pause()
                }
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engineStarted else { return }
                AppLog.log("FLAC engine configuration changed; restarting audio graph")
                self.audioEngine.stop()
                self.engineStarted = false
                self.audioEngine.prepare()
                if self.isPlaying {
                    self.startAudioEngineIfNeeded()
                    self.playerNode.play()
                }
            }
        }
    }
}
