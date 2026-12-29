import AVFoundation
import Foundation
import FLACCore

/// 在线 FLAC 精确播放引擎（方案 B 核心）。
///
/// ## 为什么存在
///
/// 远程 FLAC 走 AVPlayer 时，seek 是按平均码率估算的近似随机访问：时钟到目标、
/// 解码器落在估算偏移上，歌词与声音错位。后台 precise asset 接管通道又依赖
/// CDN Range 与弱网解析，一直不稳定。本引擎从物理上消灭问题：
///
/// 1. FLAC 头部的 **SEEKTABLE** 给出「采样点 → 字节偏移」映射，seek = 算出
///    字节偏移 → HTTP Range 只拉目标附近一小段 → libFLAC 解码 → 丢弃
///    `target - seekPoint.sample` 个样本 → **采样级精确**，几乎瞬时，流量极省；
/// 2. 解码出的 PCM 直接进 AVAudioEngine，时钟就是 AVAudioPlayerNode 的采样
///    计数——`currentTime` 是采样级精确的，不存在估算偏移；
/// 3. 无 SEEKTABLE 时回退顺序解码丢弃（FLAC 解码远快于实时），依然精确，
///    只是目标越远等待越久。
///
/// ## 线程模型
///
/// - MainActor：AVAudioEngine / AVAudioPlayerNode、对外接口、状态查询；
/// - `engineQueue`（串行）：HTTP Range 同步读取 + libFLAC 解码 + PCM 攒块；
/// - 解码块经 `DispatchQueue.main.async` 交给播放节点 scheduleBuffer；
///   `aheadSemaphore` 在未消费块数达到上限时阻塞解码循环，消费一块 signal
///   一次，配对严格（emit 一次最多 wait 到一次 signal）。
///
/// seek 期间解码循环用 ABORT 语义打断当前 `process_single`，随后
/// `FLAC__stream_decoder_flush` 复位到帧搜索状态、把游标移到 seek point 的
/// 字节偏移继续——不需要销毁重建 decoder。
///
/// 本类不是 actor：对外接口（play/pause/seek/stop/currentTime）按约定在主线程
/// 调用（AudioPlayerService 是 MainActor）；队列侧方法（解码循环/C 回调）跑在
/// engineQueue。跨线程共享字段全部由 `stateLock` 保护。
final class FLACStreamEngine {
    /// URL 扩展名为 .flac 的在线流才走本引擎。
    static func isSupportedURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "flac"
    }

    /// 一块的时长（秒）：块太小调度频繁，太大 seek 后回填迟钝。
    private static let chunkSeconds: Double = 0.2
    /// 最多提前调度的块数（块长 0.2 s → 缓冲上限 1.2 s）。
    private static let maxBufferedChunks = 6

    // 音频管线（MainActor）。
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var pcmFormat: AVAudioFormat?
    private var engineStarted = false

    // 解码与数据源（engineQueue）。
    private let engineQueue = DispatchQueue(label: "sylara.flac.engine", qos: .userInitiated)
    private let source: FLACRemoteSource
    // FLAC__StreamDecoder 经 typedef struct 导入为 Swift 结构体类型（不是
    // OpaquePointer），以指针传递。
    private var decoder: UnsafeMutablePointer<FLAC__StreamDecoder>?
    /// 传给 libFLAC 回调的 clientData：`Unmanaged.passRetained(self)` 的指针。
    /// 它持有引擎的强引用直到 decoder 被销毁——保证解码循环与 C 回调执行期间
    /// 引擎绝不先于 decoder 释放（passUnretained 会在切歌/回退时产生
    /// use-after-free 崩溃）。销毁时必须配对 release，指针本身用 stateLock 保护。
    private var clientOpaque: UnsafeMutableRawPointer?
    private var aheadSemaphore = DispatchSemaphore(value: 0)
    private var decodeLoopRunning = false

    /// libFLAC 状态常量：C enum 的 Swift case 名被去前缀/转义不可靠，
    /// 统一按 libFLAC format.h 中的枚举值用 rawValue 构造。
    private enum FLACConstant {
        static let readContinue = FLAC__StreamDecoderReadStatus(rawValue: 0)
        static let readEndOfStream = FLAC__StreamDecoderReadStatus(rawValue: 1)
        static let readAborted = FLAC__StreamDecoderReadStatus(rawValue: 2)
        static let writeContinue = FLAC__StreamDecoderWriteStatus(rawValue: 0)
        static let writeAbort = FLAC__StreamDecoderWriteStatus(rawValue: 1)
        static let initOK = FLAC__StreamDecoderInitStatus(rawValue: 0)
        static let stateEndOfStream = FLAC__StreamDecoderState(rawValue: 4)
    }

    // 引擎状态。cursor/baseSample/discardCount 由 engineQueue 读写；
    // MainActor 只在 seek 发起时改 generation，读取 baseSample 时加锁。
    private let stateLock = NSLock()
    private var cursorByteOffset: UInt64 = 0
    private var baseSample: Int64 = 0
    private var discardSamples: Int64 = 0
    private var decodeFinished = false
    private var decodeFailed = false
    private var abortDecode = false
    private var seekGeneration = 0

    // MainActor 播放状态。bufferedChunks 由主线程与 engineQueue 共同读写，
    // 一律经 stateLock（见 bufferedChunksValue / adjustBufferedChunks）。
    private(set) var isPlaying = false
    private(set) var isPrepared = false
    private(set) var sampleRate: Int = 0
    private(set) var channels: Int = 0
    private(set) var totalSamples: UInt64 = 0
    private var bufferedChunks = 0
    private var lastKnownSeconds: TimeInterval = 0
    private var didReportEnd = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    /// 采样级精确的当前播放位置（秒）。
    var currentTime: TimeInterval { readPositionSeconds() }

    /// 自然结束回调（MainActor）。
    var onEnded: (() -> Void)?
    /// 致命错误回调（MainActor）：解码/网络失败到无法继续。
    var onError: ((String) -> Void)?

    init(url: URL) {
        self.source = FLACRemoteSource(url: url)
    }

    deinit {
        // 解码循环 [weak self] 会随释放退出；decoder 与观察者就地收尾。
        // deinit 时 clientOpaque 若仍在（prepare 成功但未走 stop），同样要
        // 配对 release——decoder 的销毁块里引擎必须活到 delete 完成。
        stateLock.lock()
        let opaqueToRelease = clientOpaque
        clientOpaque = nil
        stateLock.unlock()
        if let decoder {
            let decoderToFree = decoder
            engineQueue.async { [weak self] in
                FLAC__stream_decoder_finish(decoderToFree)
                FLAC__stream_decoder_delete(decoderToFree)
                if let opaqueToRelease {
                    Unmanaged<FLACStreamEngine>.fromOpaque(opaqueToRelease).release()
                }
            }
        } else if let opaqueToRelease {
            Unmanaged<FLACStreamEngine>.fromOpaque(opaqueToRelease).release()
        }
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
    }

    // MARK: - 生命周期

    /// 打开流、解析 SEEKTABLE、初始化 libFLAC、启动解码循环。
    /// 完成后 `completion` 在主线程。
    func prepare(completion: @escaping (Result<Void, Error>) -> Void) {
        engineQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.source.open()
                guard let info = self.source.streamInfo else {
                    throw FLACEngineError.noStreamInfo
                }
                self.stateLock.lock()
                self.cursorByteOffset = info.audioDataOffset
                self.baseSample = 0
                self.discardSamples = 0
                self.decodeFinished = false
                self.decodeFailed = false
                self.abortDecode = false
                self.stateLock.unlock()

                let decoder = FLAC__stream_decoder_new()
                guard let decoder else {
                    throw FLACEngineError.decode("decoder 分配失败")
                }
                // passRetained 持有引擎直到 decoder 销毁（见 clientOpaque 注释）。
                let clientOpaque = Unmanaged.passRetained(self).toOpaque()
                stateLock.lock()
                self.clientOpaque = clientOpaque
                stateLock.unlock()
                let status = FLAC__stream_decoder_init_stream(
                    decoder,
                    { _, buffer, bytes, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            bytes?.pointee = 0
                            return FLACConstant.readAborted
                        }
                        return engine.readCallback(into: buffer, requested: bytes)
                    },
                    nil, nil, nil, nil, // 非 seekable stream：seek 由引擎自己管理游标
                    { _, frame, buffers, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else {
                            return FLACConstant.writeAbort
                        }
                        return engine.writeCallback(frame: frame, buffers: buffers)
                    },
                    nil, // metadata callback：SEEKTABLE/STREAMINFO 已由 source 自行解析
                    { _, status, client in
                        guard let engine = FLACStreamEngine.engine(from: client) else { return }
                        engine.reportDecoderError(status)
                    },
                    clientOpaque
                )
                guard status == FLACConstant.initOK else {
                    FLAC__stream_decoder_delete(decoder)
                    Unmanaged<FLACStreamEngine>.fromOpaque(clientOpaque).release()
                    self.clientOpaque = nil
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
                            + "seektable=\(self.source.seekPoints.count) points, "
                            + "header=\(info.audioDataOffset)B"
                    )
                    completion(.success(()))
                }
                self.runDecodeLoop()
            } catch {
                DispatchQueue.main.async {
                    AppLog.log("FLAC engine prepare failed: \(error.localizedDescription)")
                    completion(.failure(error))
                }
            }
        }
    }

    /// 从指定秒开始播放。
    func start(at seconds: TimeInterval, autoplay: Bool) {
        guard isPrepared, sampleRate > 0 else { return }
        performSeek(toSample: Int64(seconds * Double(sampleRate)), autoplay: autoplay)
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
        playerNode.pause()
        isPlaying = false
    }

    /// 精确 seek：seek point 字节偏移 + 丢弃差值样本。本地算术，瞬时完成，
    /// 后续声音从目标样本起（差值解码丢弃通常远快于实时）。
    func seek(to seconds: TimeInterval, autoplay: Bool) {
        guard isPrepared, sampleRate > 0 else { return }
        let target = min(max(0, seconds), max(Double(totalSamples) / Double(sampleRate), 0))
        performSeek(toSample: Int64(target * Double(sampleRate)), autoplay: autoplay)
    }

    /// 拆除：停音频、终止解码循环、释放 decoder。切歌/teardown 调用。
    func stop() {
        isPlaying = false
        isPrepared = false
        playerNode.stop()
        if engineStarted {
            audioEngine.stop()
            engineStarted = false
        }
        stateLock.lock()
        abortDecode = true
        decodeFinished = true
        let decoder = self.decoder
        self.decoder = nil
        stateLock.unlock()
        aheadSemaphore.signal()
        stateLock.lock()
        let opaque = clientOpaque
        clientOpaque = nil
        stateLock.unlock()
        if let decoder {
            engineQueue.async { [weak self] in
                FLAC__stream_decoder_finish(decoder)
                FLAC__stream_decoder_delete(decoder)
                // 配对释放 passRetained：decoder 已销毁，回调不可能再进来。
                if let opaque {
                    Unmanaged<FLACStreamEngine>.fromOpaque(opaque).release()
                }
                self?.decodeLoopRunning = false
            }
        }
    }

    // MARK: - Seek 与播放头

    private func performSeek(toSample targetSample: Int64, autoplay: Bool) {
        let clamped = max(0, targetSample)
        stateLock.lock()
        seekGeneration += 1
        stateLock.unlock()
        didReportEnd = false
        setBufferedChunks(0)
        // 清掉所有已调度缓冲；playerTime 归零，base 由队列上的 seek 重设。
        playerNode.stop()
        if autoplay {
            startAudioEngineIfNeeded()
            playerNode.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
        lastKnownSeconds = Double(clamped) / Double(max(sampleRate, 1))
        engineQueue.async { [weak self] in
            guard let self else { return }
            self.performSeekOnQueue(toSample: clamped)
        }
        // seek 改了 generation，旧循环可能已退出：保证解码循环在跑。
        resumeDecodeLoopIfNeeded()
    }

    private func performSeekOnQueue(toSample targetSample: Int64) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !decodeFailed else { return }
        let target = UInt64(max(0, targetSample))
        var sampleBase: Int64 = 0
        var byteOffset: UInt64?
        if let point = source.seekPoint(forSample: target) {
            byteOffset = point.byteOffset
            sampleBase = Int64(point.sample)
        } else {
            // 无 SEEKTABLE：顺序解码丢弃（sampleBase=0，从音频数据起点开始）。
            byteOffset = source.streamInfo?.audioDataOffset
        }
        guard let byteOffset else {
            decodeFailed = true
            DispatchQueue.main.async { [weak self] in
                self?.onError?("FLAC 流缺少可定位的起点")
            }
            return
        }
        cursorByteOffset = byteOffset
        baseSample = sampleBase
        discardSamples = Int64(target) - sampleBase
        decodeFinished = false
        abortDecode = true // 打断可能正在 process_single 的迭代，下一轮 flush 复位
        source.resetWindow(to: byteOffset)
        AppLog.log(
            "FLAC seek: target=\(target) via seekpoint@\(byteOffset)B (sampleBase=\(sampleBase), "
                + "discard=\(discardSamples) samples)"
        )
    }

    private func readPositionSeconds() -> TimeInterval {
        guard isPrepared, sampleRate > 0 else { return lastKnownSeconds }
        if isPlaying, engineStarted, audioEngine.isRunning,
           let nodeTime = playerNode.lastRenderTime,
           let time = playerNode.playerTime(forNodeTime: nodeTime),
           time.sampleTime >= 0 {
            stateLock.lock()
            let base = baseSample
            stateLock.unlock()
            let seconds = Double(base + Int64(time.sampleTime)) / Double(sampleRate)
            lastKnownSeconds = seconds
            return seconds
        }
        return lastKnownSeconds
    }

    // MARK: - 解码循环（engineQueue）

    private func runDecodeLoop() {
        engineQueue.async { [weak self] in
            guard let self else { return }
            guard !self.decodeLoopRunning else { return }
            self.decodeLoopRunning = true
            self.decodeLoop()
            self.decodeLoopRunning = false
        }
    }

    private func resumeDecodeLoopIfNeeded() {
        runDecodeLoop()
    }

    private func decodeLoop() {
        let generationAtStart: Int = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return seekGeneration
        }()
        while true {
            stateLock.lock()
            let abort = abortDecode
            let finished = decodeFinished || decodeFailed
            let generation = seekGeneration
            stateLock.unlock()
            if abort || finished || generation != generationAtStart { break }

            guard let decoder else { break }
            let ok = FLAC__stream_decoder_process_single(decoder)
            if ok == 0 { // FLAC__bool (Int32)：不能直接当 Swift Bool 用
                let state = FLAC__stream_decoder_get_state(decoder)
                stateLock.lock()
                let aborted = abortDecode
                stateLock.unlock()
                if aborted {
                    // seek 打断：flush 复位到帧搜索状态，游标已由 seek 设置。
                    FLAC__stream_decoder_flush(decoder)
                    stateLock.lock()
                    abortDecode = false
                    stateLock.unlock()
                    continue
                }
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
                    let description = String(cString: FLAC__stream_decoder_get_resolved_state_string(decoder))
                    DispatchQueue.main.async { [weak self] in
                        self?.onError?("FLAC 解码终止：\(description)")
                    }
                }
                break
            }
        }
    }

    // MARK: - libFLAC 回调（engineQueue）

    // 注意：Xcode 27 的 clang importer 把 read 回调的 `FLAC__byte **buffer`
    // 呈现为单层缓冲指针（decoder 预分配的缓冲区），直接 memcpy 即可，
    // 不要再解引用替换指针——与开源 Swift+libFLAC 集成的通用写法一致。
    private func readCallback(
        into buffer: UnsafeMutablePointer<FLAC__byte>?,
        requested: UnsafeMutablePointer<Int>?
    ) -> FLAC__StreamDecoderReadStatus {
        guard let buffer, let requested else {
            return FLACConstant.readAborted
        }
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
            // 写进 decoder 预分配的缓冲（回调返回后解码器立即消费该内容）。
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(buffer, base, data.count)
                }
            }
            requested.pointee = data.count
            return data.isEmpty
                ? FLACConstant.readEndOfStream
                : FLACConstant.readContinue
        } catch {
            stateLock.lock()
            decodeFailed = true
            stateLock.unlock()
            requested.pointee = 0
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                self?.onError?(message)
            }
            return FLACConstant.readAborted
        }
    }

    /// write callback：FLAC int32 平面缓冲 → Float32 planar，攒够一块交给播放。
    private func writeCallback(
        frame: UnsafePointer<FLAC__Frame>?,
        buffers: UnsafePointer<UnsafePointer<FLAC__int32>?>?
    ) -> FLAC__StreamDecoderWriteStatus {
        guard let frame, let buffers else {
            return FLACConstant.writeAbort
        }
        let header = frame.pointee.header
        let blocksize = Int(header.blocksize)
        let frameChannels = Int(header.channels)
        guard blocksize > 0, frameChannels > 0 else {
            return FLACConstant.writeContinue
        }
        let scale = Float(Int64(1) << Int(max(1, Int(header.bits_per_sample)) - 1))
        let chunkFrames = Int(Double(sampleRate) * Self.chunkSeconds)
        var staging: [[Float32]] = []
        var index = 0
        while index < blocksize {
            stateLock.lock()
            let discard = discardSamples
            let finished = decodeFinished || decodeFailed
            stateLock.unlock()
            if finished { return FLACConstant.writeContinue }
            if discard > 0 {
                // seek 差值样本：只解码丢弃，不出声（解码远快于实时）。
                let take = min(Int(discard), blocksize - index)
                stateLock.lock()
                discardSamples = discard - Int64(take)
                stateLock.unlock()
                index += take
                continue
            }
            if staging.isEmpty {
                staging = (0..<frameChannels).map { _ in [] }
            }
            let take = min(max(chunkFrames - (staging.first?.count ?? 0), 1), blocksize - index)
            for channel in 0..<frameChannels {
                let samples = buffers[channel]
                if let samples {
                    for i in index..<index + take {
                        staging[channel].append(Float32(samples[i]) / scale)
                    }
                } else {
                    staging[channel].append(contentsOf: [Float32](repeating: 0, count: take))
                }
            }
            index += take
            if staging[0].count >= chunkFrames {
                emitChunk(staging, frames: staging[0].count)
                staging = []
            }
        }
        if let first = staging.first, first.count > 0 {
            emitChunk(staging, frames: first.count)
        }
        return FLACConstant.writeContinue
    }

    /// 把一块 PCM 交给 MainActor 调度播放；未消费块满则阻塞直到消费一块。
    private func emitChunk(_ planes: [[Float32]], frames: Int) {
        guard frames > 0, let format = pcmFormat else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        guard let buffer else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<min(Int(format.channelCount), planes.count) {
            planes[channel].withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    buffer.floatChannelData?[channel].update(from: base, count: frames)
                }
            }
        }
        let generation = currentGeneration()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // seek 之后到达的旧代块直接丢弃。
            guard generation == self.currentGeneration() else { return }
            self.adjustBufferedChunks(by: 1)
            self.playerNode.scheduleBuffer(buffer) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.adjustBufferedChunks(by: -1)
                    self.aheadSemaphore.signal()
                    self.checkPlaybackEnd()
                }
            }
        }
        // 未消费块数达到上限时阻塞解码循环（消费一块 signal 一次，配对严格）。
        while true {
            stateLock.lock()
            let stop = abortDecode || decodeFinished || decodeFailed
            let buffered = bufferedChunks
            stateLock.unlock()
            if stop { return }
            if buffered < Self.maxBufferedChunks { return }
            aheadSemaphore.wait()
        }
    }

    private func checkPlaybackEnd() {
        guard !didReportEnd, decodeFinishedValue(), bufferedChunksValue() <= 0 else { return }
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

    private func bufferedChunksValue() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return bufferedChunks
    }

    private func adjustBufferedChunks(by delta: Int) {
        stateLock.lock()
        bufferedChunks = max(0, bufferedChunks + delta)
        stateLock.unlock()
    }

    private func setBufferedChunks(_ value: Int) {
        stateLock.lock()
        bufferedChunks = value
        stateLock.unlock()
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
            // 引擎自包含会话管理：category 幂等（service 通常已设过 playback），
            // active 确保任何入口（切歌/恢复/seek 续播）都有可用会话。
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
        // 丢同步/CRC 错误：libFLAC 会自动重新同步帧边界，不终止解码。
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
