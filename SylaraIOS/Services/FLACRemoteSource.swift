import Foundation

/// 在线 FLAC 流的远程数据源：负责「FLAC 容器元数据解析」与「HTTP Range 字节读取」。
///
/// 设计动机见 `FLACStreamEngine`。要点：
/// - FLAC 头部（`fLaC` magic + metadata blocks）给出 STREAMINFO（采样率/声道/位深/
///   总样本）与 SEEKTABLE（采样点 → 字节偏移映射表）。SEEKTABLE 是精确 seek 的
///   物理依据：seek 时算出字节偏移，只拉目标附近的一小段就能解码到采样级精度。
/// - 字节读取是「顺序窗口」模型：解码器顺序消费，窗口 miss 时从游标处 Range
///   拉一整段（1 MB）重填窗口；seek 会把窗口重置到新的字节偏移。不需要回读
///   旧数据的场景（本引擎 seek 从不回读），因此无需 LRU 分片缓存。
///
/// 全部方法应在引擎的串行队列上调用（内含同步网络等待）。
final class FLACRemoteSource: @unchecked Sendable {
    struct StreamInfo: Equatable {
        var sampleRate: Int = 0
        var channels: Int = 0
        var bitDepth: Int = 0
        var totalSamples: UInt64 = 0
        var audioDataOffset: UInt64 = 0
    }

    struct SeekPoint: Equatable {
        let sample: UInt64
        let byteOffset: UInt64
    }

    private static let metadataProbeLimit: UInt64 = 4 * 1_000_000
    /// 顺序解码的预取窗口：一次 Range 拉这么多，分多次喂给解码器。
    private static let sequentialWindow: Int = 1_000_000

    let url: URL
    private(set) var streamInfo: StreamInfo?
    private(set) var seekPoints: [SeekPoint] = []
    private(set) var isOpen = false
    private(set) var fileSize: Int64 = 0
    /// 最近一次请求的诊断信息（状态码/内容类型/字节量），open 失败时打进日志。
    private(set) var lastDiagnostics = ""

    private let lock = NSLock()
    private var windowData: Data = Data()
    private var windowStart: UInt64 = 0

    init(url: URL) {
        self.url = url
    }

    /// 打开流：Range 拉取头部并解析全部 metadata blocks（跳过 PICTURE 等大块
    /// 的内容，只读块头）。同步方法，须在引擎队列调用。
    func open() throws {
        guard !isOpen else { return }
        // 头部探测：从 256 KB 起步，遇到未读完的 metadata 再加量（上限 4 MB，
        // 覆盖嵌大封面的 FLAC；SEEKTABLE 通常紧跟 STREAMINFO，很小）。
        var probe: UInt64 = 256 * 1024
        while true {
            let head = try syncRead(offset: 0, length: Int(min(probe, Self.metadataProbeLimit)))
            guard let head, head.count >= 4 else {
                throw FLACEngineError.network("头部拉取失败（\(head?.count ?? 0) bytes）")
            }
            // 显式取前 4 字节构造数组比较，不用 starts(with:)：排除 Data 切片
            // startIndex 等集合语义带来的任何歧义；诊断里带上 startIndex。
            let magic = [UInt8](head.prefix(4))
            guard magic == [0x66, 0x6C, 0x61, 0x63] else { // "fLaC"
                let preview = head.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
                AppLog.log(
                    "FLAC head mismatch: bytes=\(head.count) startIndex=\(head.startIndex) "
                        + "preview=\(preview) diag=\(lastDiagnostics) url=\(url.absoluteString)"
                )
                throw FLACEngineError.notFLAC
            }
            if let info = try parseMetadata(head) {
                streamInfo = info
                break
            }
            if probe >= Self.metadataProbeLimit {
                throw FLACEngineError.metadataTruncated
            }
            probe *= 2
        }
        isOpen = true
    }

    /// SEEKTABLE 里 <= 目标样本的最近一个 seek point 的字节偏移。
    /// 没有 SEEKTABLE 时返回 nil（引擎回退顺序解码丢弃）。
    func seekPoint(forSample target: UInt64) -> SeekPoint? {
        guard !seekPoints.isEmpty else { return nil }
        var best: SeekPoint?
        for point in seekPoints where point.sample <= target {
            best = point
        }
        return best
    }

    /// 同步读一段字节：窗口命中直接给；miss 则从 offset 重填窗口。
    func readBytes(offset: UInt64, length: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if offset >= windowStart,
           offset &+ UInt64(length) <= windowStart &+ UInt64(windowData.count) {
            let start = Int(offset - windowStart)
            let end = start + length
            return windowData.subdata(in: start..<end)
        }
        let fetched = try syncRead(offset: offset, length: max(length, Self.sequentialWindow)) ?? Data()
        windowStart = offset
        windowData = fetched
        guard fetched.count >= length else {
            throw FLACEngineError.network("Range 读取不足 @\(offset)（要 \(length)，得 \(fetched.count)）")
        }
        return fetched.prefix(length)
    }

    /// 解码游标跳转（seek）：丢弃旧窗口，下一次 readBytes 从新偏移重填。
    func resetWindow(to offset: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        windowStart = offset
        windowData = Data()
    }

    // MARK: - 私有

    /// 解析 metadata blocks；返回 nil 表示窗口内 metadata 未读完（需要更大探测）。
    private func parseMetadata(_ data: Data) throws -> StreamInfo? {
        var cursor = 4 // "fLaC"
        var info = StreamInfo()
        var last = false
        while !last {
            guard data.count - cursor >= 4 else { return nil }
            let header = [UInt8](data[cursor..<cursor + 4])
            last = header[0] & 0x80 != 0
            let type = header[0] & 0x7F
            let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            let bodyStart = cursor + 4
            guard data.count - bodyStart >= length else {
                // 大块（如 PICTURE）内容未在窗口内。SEEKTABLE(type 3) 一定紧跟在
                // STREAMINFO 附近的惯例下，STREAMINFO 没到手才扩大窗口重试；
                // 其余情况（PICTURE 等）内容无用，直接视为读完。
                if info.sampleRate == 0 || type == 3 || type == 4 {
                    return nil
                }
                last = true
                break
            }
            let body = data.subdata(in: bodyStart..<bodyStart + length)
            switch type {
            case 0:
                info = try parseStreamInfo(body)
            case 3:
                seekPoints = parseSeekTable(body)
            default:
                break
            }
            cursor = bodyStart + length
        }
        guard info.sampleRate > 0 else { throw FLACEngineError.noStreamInfo }
        info.audioDataOffset = UInt64(cursor)
        return info
    }

    /// STREAMINFO（34 bytes）的位打包解析。
    private func parseStreamInfo(_ body: Data) throws -> StreamInfo {
        guard body.count >= 34 else { throw FLACEngineError.noStreamInfo }
        let bytes = [UInt8](body)
        func bits(_ from: Int, _ count: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<count {
                let bit = from + index
                let byteBit = UInt64(bytes[bit / 8])
                let shift = 7 - UInt64(bit % 8)
                value = (value << 1) | ((byteBit >> shift) & 1)
            }
            return value
        }
        // 16 min block, 16 max block, 24 min frame, 24 max frame → 前 80 位。
        let sampleRate = Int(bits(80, 20))
        let channels = Int(bits(100, 3)) + 1
        let bitDepth = Int(bits(103, 5)) + 1
        let totalSamples = bits(108, 36)
        guard sampleRate > 0, channels > 0 else { throw FLACEngineError.noStreamInfo }
        return StreamInfo(
            sampleRate: sampleRate,
            channels: channels,
            bitDepth: bitDepth,
            totalSamples: totalSamples,
            audioDataOffset: 0
        )
    }

    private func parseSeekTable(_ body: Data) -> [SeekPoint] {
        let count = body.count / 18
        var points: [SeekPoint] = []
        points.reserveCapacity(count)
        let bytes = [UInt8](body)
        for index in 0..<count {
            let base = index * 18
            var sample: UInt64 = 0
            var offset: UInt64 = 0
            for i in 0..<8 { sample = (sample << 8) | UInt64(bytes[base + i]) }
            for i in 8..<16 { offset = (offset << 8) | UInt64(bytes[base + i]) }
            // 0xFFFF...F 是占位符（指向文件的 frame），流式播放用不到，跳过。
            guard sample != UInt64.max else { continue }
            points.append(SeekPoint(sample: sample, byteOffset: offset))
        }
        return points
    }

    /// 同步 Range 读取（引擎串行队列上调用）。顺带记录 Content-Range 总长。
    private func syncRead(offset: UInt64, length: Int) throws -> Data? {
        var request = URLRequest(url: url)
        let end = offset &+ UInt64(length) &- 1
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 15
        let semaphore = DispatchSemaphore(value: 0)
        var payload: Data?
        var status = -1
        var contentType = "-"
        var total = Int64(0)
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            defer { semaphore.signal() }
            if let response = response as? HTTPURLResponse {
                status = response.statusCode
                contentType = response.value(forHTTPHeaderField: "Content-Type") ?? "-"
            }
            if let self {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "-"
                self.lastDiagnostics = "status=\(statusCode) type=\(contentType) bytes=\(data?.count ?? -1) err=\(error?.localizedDescription ?? "none")"
            }
            guard error == nil else { return }
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return }
            payload = data
            if let contentRange = http.allHeaderFields["Content-Range"] as? String,
               let totalToken = contentRange.split(separator: "/").last,
               let parsed = Int64(totalToken) {
                total = parsed
            }
        }.resume()
        semaphore.wait()
        if total > 0, fileSize == 0 {
            fileSize = total
        }
        return payload
    }
}

enum FLACEngineError: LocalizedError {
    case notFLAC
    case noStreamInfo
    case metadataTruncated
    case network(String)
    case decode(String)
    case audioEngine(String)

    var errorDescription: String? {
        switch self {
        case .notFLAC: return "不是 FLAC 流"
        case .noStreamInfo: return "FLAC 流缺少 STREAMINFO"
        case .metadataTruncated: return "FLAC 元数据读取不完整"
        case .network(let detail): return "网络读取失败：\(detail)"
        case .decode(let detail): return "FLAC 解码失败：\(detail)"
        case .audioEngine(let detail): return "音频引擎启动失败：\(detail)"
        }
    }
}
