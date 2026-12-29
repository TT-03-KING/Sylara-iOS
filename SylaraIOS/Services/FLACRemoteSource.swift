import Foundation

/// 在线 FLAC 远程数据源（网易云 CDN）：
/// - `open()` 先探测 `206 + Content-Range`，不支持 Range 立即判定引擎不适用；
/// - metadata 逐块按块头长度读取，只下载 STREAMINFO(34B) 与 SEEKTABLE，
///   PICTURE 等大块只跳过不下载（旧版 4MB 探测上限会因此失败）；
/// - 解码期用 1 MB 滑动窗口按需 Range 拉取，带 3 次重试与部分读（允许每次
///   返回少于请求字节数，libFLAC 的 read_callback 契约允许，弱网抖动自愈）。
///
/// 全部方法在引擎的串行 decodeQueue 上调用；内部锁仅保护窗口状态。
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

    private static let sequentialWindow = 1_000_000
    private static let maxRetries = 3
    private static let timeout: TimeInterval = 15

    let url: URL
    private(set) var streamInfo: StreamInfo?
    private(set) var seekPoints: [SeekPoint] = []
    private(set) var isOpen = false
    private(set) var fileSize: Int64 = 0
    private(set) var lastDiagnostics = ""

    private let lock = NSLock()
    private var windowData: Data = Data()
    private var windowStart: UInt64 = 0

    init(url: URL) {
        self.url = url
    }

    /// 探测 Range 支持并逐块解析 FLAC metadata。
    func open() throws {
        guard !isOpen else { return }
        // 1) 206 探测：一次 1 字节 Range，拿到 Content-Range 总长。
        //    服务器忽略 Range 返回 200 或缺少 Content-Range → 引擎不适用。
        let probe = try rangeRequest(offset: 0, length: 1)
        guard probe.status == 206, probe.totalLength > 0 else {
            throw FLACEngineError.rangeUnsupported(
                "status=\(probe.status) content-range=\(probe.contentRange) type=\(probe.contentType)"
            )
        }
        fileSize = probe.totalLength
        AppLog.log("FLAC range probe: status=206 total=\(fileSize)B type=\(probe.contentType)")

        // 2) 校验 fLaC magic（显式字节数组比较，避开 Data slice 语义歧义）。
        let magicData = try readExact(offset: 0, length: 4)
        let magic = [UInt8](magicData.prefix(4))
        // 官方 magic 是 "fLaC"（大写 L、大写 C）= 66 4C 61 43，不是 "flac"。
        guard magic == [0x66, 0x4C, 0x61, 0x43] else {
            let preview = magic.map { String(format: "%02X", $0) }.joined(separator: " ")
            throw FLACEngineError.notFLAC("magic=\(preview) diag=\(lastDiagnostics)")
        }

        // 3) 逐块读 metadata header，只取 STREAMINFO 与 SEEKTABLE 的 body。
        var cursor: UInt64 = 4
        var info = StreamInfo()
        while true {
            guard cursor + 4 <= UInt64(max(fileSize, 0)) else {
                throw FLACEngineError.metadataTruncated
            }
            let header = [UInt8](try readExact(offset: cursor, length: 4).prefix(4))
            let isLast = header[0] & 0x80 != 0
            let type = header[0] & 0x7F
            let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
            let bodyStart = cursor + 4
            guard bodyStart + UInt64(length) <= UInt64(max(fileSize, 0)) else {
                throw FLACEngineError.metadataTruncated
            }
            switch type {
            case 0: // STREAMINFO
                guard length >= 34 else { throw FLACEngineError.noStreamInfo }
                info = try parseStreamInfo(try readExact(offset: bodyStart, length: 34))
            case 3: // SEEKTABLE
                let body = try readMetadataBody(offset: bodyStart, length: length)
                seekPoints = parseSeekTable(body)
            default:
                // PICTURE / PADDING / APPLICATION 等：跳过，不下载内容。
                break
            }
            cursor = bodyStart + UInt64(length)
            if isLast { break }
        }
        guard info.sampleRate > 0 else { throw FLACEngineError.noStreamInfo }
        info.audioDataOffset = cursor
        streamInfo = info
        isOpen = true
        AppLog.log(
            "FLAC metadata ready: \(info.sampleRate)Hz \(info.channels)ch "
                + "\(info.bitDepth)bit \(info.totalSamples) samples, "
                + "seektable=\(seekPoints.count) points, audio@\(cursor)B"
        )
    }

    /// SEEKTABLE 里 <= 目标样本的最近一个 seek point。
    func seekPoint(forSample target: UInt64) -> SeekPoint? {
        var best: SeekPoint?
        for point in seekPoints where point.sample <= target {
            best = point
        }
        return best
    }

    /// 按顺序读一段字节。允许部分读取（返回少于 length），调用方须按实际
    /// 字节数推进偏移；只有到达文件尾且读到 0 字节才表示 EOS。
    func readBytes(offset: UInt64, length: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if offset >= windowStart,
           offset &+ UInt64(length) <= windowStart &+ UInt64(windowData.count) {
            let start = Int(offset - windowStart)
            return windowData.subdata(in: start..<(start + length))
        }
        let available = UInt64(max(fileSize, 0)).saturatingSub(offset)
        guard available > 0 else { return Data() }
        let desired = Int(min(UInt64(max(length, Self.sequentialWindow)), available))
        let fetched = try rangeRequest(offset: offset, length: desired).data
        windowStart = offset
        windowData = fetched
        if fetched.isEmpty {
            throw FLACEngineError.network("Range 读取返回空数据 @\(offset)")
        }
        return fetched.prefix(min(length, fetched.count))
    }

    /// 重置顺序窗口（seek 后调用）。
    func resetWindow(to offset: UInt64) {
        lock.lock()
        windowStart = offset
        windowData = Data()
        lock.unlock()
    }

    // MARK: - 私有

    private func readExact(offset: UInt64, length: Int) throws -> Data {
        var collected = Data()
        var cursor = offset
        while collected.count < length {
            let chunk = try rangeRequest(offset: cursor, length: length - collected.count).data
            if chunk.isEmpty {
                throw FLACEngineError.network("Range 读取不足 @\(cursor)（要 \(length - collected.count)）")
            }
            collected.append(chunk)
            cursor += UInt64(chunk.count)
        }
        return collected
    }

    private func readMetadataBody(offset: UInt64, length: Int) throws -> Data {
        // 大 SEEKTABLE 分片拉，避免单次请求过大。
        let slice = 128 * 1024
        var collected = Data()
        var cursor = offset
        var left = length
        while left > 0 {
            let take = min(left, slice)
            let chunk = try rangeRequest(offset: cursor, length: take).data
            if chunk.isEmpty {
                throw FLACEngineError.network("SEEKTABLE 读取不足 @\(cursor)")
            }
            collected.append(chunk)
            cursor += UInt64(chunk.count)
            left -= chunk.count
        }
        return collected
    }

    private struct RangeResult {
        var data: Data = Data()
        var status: Int = -1
        var contentType: String = "-"
        var contentRange: String = "-"
        var totalLength: Int64 = 0
    }

    /// 带重试的 Range 请求；要求 206（引擎前提是 CDN 支持字节范围）。
    private func rangeRequest(offset: UInt64, length: Int) throws -> RangeResult {
        var lastError = "unknown"
        for attempt in 0..<Self.maxRetries {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: 0.25 * Double(1 << (attempt - 1)))
            }
            var request = URLRequest(url: url)
            let end = offset &+ UInt64(length) &- 1
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            request.timeoutInterval = Self.timeout
            let semaphore = DispatchSemaphore(value: 0)
            var result = RangeResult()
            var transportError: Error?
            URLSession.shared.dataTask(with: request) { data, response, error in
                defer { semaphore.signal() }
                transportError = error
                if let http = response as? HTTPURLResponse {
                    result.status = http.statusCode
                    result.contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "-"
                    result.contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? "-"
                    if let totalToken = result.contentRange.split(separator: "/").last,
                       let parsed = Int64(totalToken) {
                        result.totalLength = parsed
                    }
                }
                result.data = data ?? Data()
            }.resume()
            semaphore.wait()
            lastDiagnostics = "status=\(result.status) range=\(result.contentRange) "
                + "type=\(result.contentType) bytes=\(result.data.count) "
                + "err=\(transportError?.localizedDescription ?? "none") attempt=\(attempt)"
            if transportError == nil, result.status == 206 {
                return result
            }
            lastError = lastDiagnostics
        }
        throw FLACEngineError.network("Range 失败 @\(offset) len=\(length): \(lastError)")
    }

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
            guard sample != UInt64.max else { continue }
            points.append(SeekPoint(sample: sample, byteOffset: offset))
        }
        return points
    }
}

private extension UInt64 {
    func saturatingSub(_ other: UInt64) -> UInt64 {
        self >= other ? self - other : 0
    }
}

enum FLACEngineError: LocalizedError {
    case rangeUnsupported(String)
    case notFLAC(String)
    case noStreamInfo
    case metadataTruncated
    case network(String)
    case decode(String)
    case audioEngine(String)

    var errorDescription: String? {
        switch self {
        case .rangeUnsupported(let detail): return "CDN 不支持 Range：\(detail)"
        case .notFLAC(let detail): return "不是原生 FLAC 流：\(detail)"
        case .noStreamInfo: return "FLAC 流缺少 STREAMINFO"
        case .metadataTruncated: return "FLAC 元数据读取不完整"
        case .network(let detail): return "网络读取失败：\(detail)"
        case .decode(let detail): return "FLAC 解码失败：\(detail)"
        case .audioEngine(let detail): return "音频引擎启动失败：\(detail)"
        }
    }
}
