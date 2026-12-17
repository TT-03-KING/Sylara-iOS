import AVFoundation
import Foundation

/// 一首歌用于匹配动态封面的信息快照。
///
/// `Song` 是 SwiftData 模型，不跨 actor 传递；这里在进入异步前把需要的字段
/// 抄成值类型。
struct MotionCoverQuery: Hashable, Sendable {
    let songID: UUID
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
}

/// Apple Music 网页动态封面：解析公开页面的 `serialized-server-data`，按专辑
/// 匹配到对应的 HLS 动态封面并下载到本地缓存。
///
/// 不是官方 API：页面结构变化时只表现为“没有动态封面”，静态封面照常显示。
/// 默认关闭，只有用户在设置里打开才发请求。
actor MotionCoverStore {
    static let shared = MotionCoverStore()

    private let session: URLSession
    private let directory: URL
    private static let maximumBytes = 16 * 1024 * 1024
    private var misses: Set<UUID> = []
    private var inFlight: [UUID: Task<URL?, Never>] = [:]
    private var remoteInFlight: [UUID: Task<URL?, Never>] = [:]

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 90
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        session = URLSession(configuration: configuration)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = support.appendingPathComponent("MotionCovers", isDirectory: true)
    }

    /// 只查本地已缓存的动态封面；锁屏动画封面用它，不发网络请求。
    func cachedAssetURL(for songID: UUID) async -> URL? {
        let destination = directory.appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
    }

    func asset(for query: MotionCoverQuery) async -> URL? {
        let destination = directory.appendingPathComponent("\(query.songID.uuidString).mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        if misses.contains(query.songID) { return nil }
        if let running = inFlight[query.songID] { return await running.value }

        let task = Task<URL?, Never> { [session, directory] in
            do {
                guard let video = try await MotionCoverStore.findVideo(for: query, session: session) else {
                    return nil
                }
                let data = try await MotionCoverStore.download(video, session: session)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                return destination
            } catch {
                return nil
            }
        }
        inFlight[query.songID] = task
        let result = await task.value
        inFlight[query.songID] = nil
        if result == nil {
            misses.insert(query.songID)
            AppLog.log("Motion cover miss: \(query.title) / \(query.artist)")
        } else {
            AppLog.log("Motion cover cached: \(query.title) / \(query.artist) -> \(result?.lastPathComponent ?? "")")
        }
        return result
    }

    /// 把第三方动态封面 mp4 下载到与 Apple Music 相同的缓存槽。
    ///
    /// 只在播放页已经拿不到 Apple motion video 时调用；下次同一首歌直接命中本地文件。
    func cacheRemoteCover(for songID: UUID, from rawURL: URL) async -> URL? {
        let destination = directory.appendingPathComponent("\(songID.uuidString).mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        // 网易云返回 http 直链；ATS 会直接拒绝，这里升级到 https。
        guard let remoteURL = rawURL.upgradedToHTTPS else {
            AppLog.log("Motion cover remote download rejected scheme: \(rawURL.scheme ?? "")")
            return nil
        }
        // 播放页和锁屏预取可能同时触发；只发一次下载。
        if let running = remoteInFlight[songID] {
            return await running.value
        }
        let task = Task<URL?, Never> { [session, directory] in
            do {
                let (data, response) = try await session.data(from: remoteURL)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      !data.isEmpty,
                      data.count <= MotionCoverStore.maximumBytes else {
                    AppLog.log("Motion cover remote download rejected: \(remoteURL.absoluteString)")
                    return nil
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                AppLog.log("Motion cover remote cached: \(destination.lastPathComponent) bytes=\(data.count)")
                return destination
            } catch {
                AppLog.log("Motion cover remote download failed: \(error.localizedDescription)")
                return nil
            }
        }
        remoteInFlight[songID] = task
        let result = await task.value
        remoteInFlight[songID] = nil
        if result == nil { misses.insert(songID) }
        return result
    }

    /// 同步查本地动态封面缓存。播放页切歌/切回封面时先用它，避免先显示静态帧。
    nonisolated static func cachedFileURL(for songID: UUID?) -> URL? {
        guard let songID else { return nil }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = support
            .appendingPathComponent("MotionCovers", isDirectory: true)
            .appendingPathComponent("\(songID.uuidString).mp4")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 把 1:1 的动态封面合成到 3:4 画布（720x960）。
    ///
    /// 3x4 动态封面 key 要求视频宽高比匹配；网易云兜底的 mp4 是正方形，直接
    /// 交给系统会被忽略而退回静态预览。这里把原视频按比例缩放居中，上下用
    /// 已生成的 3:4 模糊底静态循环视频垫底，导出成一个新的 mp4。
    func composeTallMotion(
        foreground: URL,
        background: URL,
        destination: URL
    ) async -> Bool {
        let fgAsset = AVURLAsset(url: foreground)
        let bgAsset = AVURLAsset(url: background)
        guard let fgTrack = try? await fgAsset.loadTracks(withMediaType: .video).first,
              let bgTrack = try? await bgAsset.loadTracks(withMediaType: .video).first,
              let fgDuration = try? await fgAsset.load(.duration),
              let bgDuration = try? await bgAsset.load(.duration),
              fgDuration.seconds.isFinite, fgDuration.seconds > 0,
              bgDuration.seconds.isFinite, bgDuration.seconds > 0 else {
            return false
        }

        let renderSize = CGSize(width: 720, height: 960)
        let composition = AVMutableComposition()
        guard let bgComp = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ),
        let fgComp = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { return false }

        do {
            // 背景循环补到前景时长：前景通常是 4s 或十几秒，背景静态循环 3s。
            var cursor = CMTime.zero
            while cursor < fgDuration {
                let remaining = CMTimeSubtract(fgDuration, cursor)
                let chunk = CMTimeMinimum(bgDuration, remaining)
                guard chunk.seconds > 0 else { break }
                try bgComp.insertTimeRange(
                    CMTimeRange(start: .zero, duration: chunk),
                    of: bgTrack,
                    at: cursor
                )
                cursor = CMTimeAdd(cursor, chunk)
            }
            try fgComp.insertTimeRange(
                CMTimeRange(start: .zero, duration: fgDuration),
                of: fgTrack,
                at: .zero
            )
        } catch {
            AppLog.log("Motion cover tall compose insert failed: \(error.localizedDescription)")
            return false
        }

        let fgNatural = (try? await fgTrack.load(.naturalSize))
            ?? CGSize(width: 720, height: 720)
        let fgTransform = (try? await fgTrack.load(.preferredTransform)) ?? .identity
        let bgNatural = (try? await bgTrack.load(.naturalSize)) ?? renderSize
        let bgTransform = (try? await bgTrack.load(.preferredTransform)) ?? .identity

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 24)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: fgDuration)

        let bgScale = CGAffineTransform(
            scaleX: renderSize.width / max(bgNatural.width, 1),
            y: renderSize.height / max(bgNatural.height, 1)
        )
        let bgLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: bgComp)
        bgLayer.setTransform(bgTransform.concatenating(bgScale), at: .zero)

        let fit = min(
            renderSize.width / max(fgNatural.width, 1),
            renderSize.height / max(fgNatural.height, 1)
        )
        let scaledWidth = fgNatural.width * fit
        let scaledHeight = fgNatural.height * fit
        let fgLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: fgComp)
        fgLayer.setTransform(
            fgTransform
                .concatenating(CGAffineTransform(scaleX: fit, y: fit))
                .concatenating(
                    CGAffineTransform(
                        translationX: (renderSize.width - scaledWidth) / 2,
                        y: (renderSize.height - scaledHeight) / 2
                    )
                ),
            at: .zero
        )
        // 数组第一个在最上层：前景动态视频盖在模糊底之上。
        instruction.layerInstructions = [fgLayer, bgLayer]
        videoComposition.instructions = [instruction]

        try? FileManager.default.removeItem(at: destination)
        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetHighestQuality
        ) else { return false }
        export.videoComposition = videoComposition
        export.outputURL = destination
        export.outputFileType = .mp4
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously {
                continuation.resume()
            }
        }
        if export.status != .completed {
            AppLog.log(
                "Motion cover tall compose export failed: "
                    + (export.error?.localizedDescription ?? "status=\(export.status.rawValue)")
            )
            try? FileManager.default.removeItem(at: destination)
            return false
        }
        return true
    }

    // MARK: - 匹配

    private struct AlbumHit: Sendable {
        let id: String
        let title: String
        let artists: [String]
    }

    private struct SongHit: Sendable {
        let albumID: String
        let title: String
        let artists: [String]
    }

    private struct AlbumPage {
        let id: String
        let title: String
        let artists: [String]
        let tracks: [(title: String, duration: TimeInterval)]
        let tallVideo: URL?
        let squareVideo: URL?
    }

    private static func findVideo(for query: MotionCoverQuery, session: URLSession) async throws -> URL? {
        guard !query.album.isEmpty,
              !query.artist.isEmpty else { return nil }
        let searchAlbum = try await searchHTML(term: "\(query.album) \(query.artist)", session: session)
        if let parsed = parseSearch(searchAlbum) {
            let albums = parsed.albums.filter {
                sameRelease($0.title, query.album) && creditsArtist($0.artists, query.artist)
            }
            let exact = albums.filter { normalized($0.title) == normalized(query.album) }
            if let video = try await openAlbums((exact.isEmpty ? albums : exact).map(\.id), query: query, session: session) {
                return video
            }
        }
        let searchSong = try await searchHTML(term: "\(query.title) \(query.artist)", session: session)
        if let parsed = parseSearch(searchSong) {
            let songs = parsed.songs.filter {
                titleMatches($0.title, query.title) && creditsArtist($0.artists, query.artist)
            }
            var ids: [String] = []
            for song in songs where !ids.contains(song.albumID) {
                ids.append(song.albumID)
            }
            if let video = try await openAlbums(ids, query: query, session: session) {
                return video
            }
        }
        return nil
    }

    private static func openAlbums(_ ids: [String], query: MotionCoverQuery, session: URLSession) async throws -> URL? {
        var opened = 0
        for id in ids where opened < 4 {
            opened += 1
            let html = try await page("album/\(id)", session: session)
            guard let album = parseAlbum(html) else {
                AppLog.log("Motion cover album page unparsed: album=\(id)")
                continue
            }
            guard sameRelease(album.title, query.album) || titleMatches(album.title, query.album) else { continue }
            let hasTrack = album.tracks.contains {
                titleMatches($0.title, query.title) && abs($0.duration - query.duration) <= 6
            }
            guard hasTrack else { continue }
            if let url = album.tallVideo ?? album.squareVideo {
                AppLog.log("Motion cover video found: album=\(id)")
                return url
            }
            AppLog.log("Motion cover album matched but no video: album=\(id)")
        }
        return nil
    }

    // MARK: - 网页请求与解析

    private static func searchHTML(term: String, session: URLSession) async throws -> String {
        let encoded = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? term
        return try await page("search?term=\(encoded)", session: session)
    }

    private static func page(_ path: String, session: URLSession) async throws -> String {
        guard let url = URL(string: "https://music.apple.com/cn/\(path)") else { return "" }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func parseSearch(_ html: String) -> (albums: [AlbumHit], songs: [SongHit])? {
        guard let sections = sections(from: html) else { return nil }

        // Apple Music 把同一个搜索结果拆成多条重复 item：有的只有标题、有的
        // 只有艺人。这里按 id 聚合，不再要求单条同时有两者。
        var albumTitles: [String: String] = [:]
        var albumArtists: [String: [String]] = [:]
        var songTitles: [String: String] = [:]
        var songArtists: [String: [String]] = [:]
        var songAlbumIDs: [String: String] = [:]

        for item in sections.flatMap(items) {
            guard let descriptor = item["contentDescriptor"] as? [String: Any],
                  let kind = descriptor["kind"] as? String,
                  let id = descriptor["identifiers"].flatMap({ ($0 as? [String: Any])?["storeAdamID"] as? String }) else { continue }
            let title = (item["title"] as? String)
                ?? titles(item["titleLinks"]).first
                ?? ""
            let artists = titles(item["subtitleLinks"])

            switch kind {
            case "album":
                if !title.isEmpty { albumTitles[id] = title }
                if !artists.isEmpty {
                    var existing = albumArtists[id] ?? []
                    for artist in artists where !existing.contains(artist) {
                        existing.append(artist)
                    }
                    albumArtists[id] = existing
                }
            case "song":
                if !title.isEmpty { songTitles[id] = title }
                if !artists.isEmpty {
                    var existing = songArtists[id] ?? []
                    for artist in artists where !existing.contains(artist) {
                        existing.append(artist)
                    }
                    songArtists[id] = existing
                }
                if let rawURL = descriptor["url"] as? String,
                   let parts = URLComponents(string: rawURL),
                   parts.path.contains("/album/"),
                   let albumID = parts.path.split(separator: "/").last.map(String.init),
                   Int(albumID) != nil {
                    songAlbumIDs[id] = albumID
                }
            default:
                continue
            }
        }

        var albums: [AlbumHit] = []
        var seenAlbums = Set<String>()
        for (id, title) in albumTitles {
            let artists = albumArtists[id] ?? []
            guard seenAlbums.insert(id).inserted, !title.isEmpty, !artists.isEmpty else { continue }
            albums.append(AlbumHit(id: id, title: title, artists: artists))
        }

        var songs: [SongHit] = []
        var seenSongs = Set<String>()
        for (id, title) in songTitles {
            let artists = songArtists[id] ?? []
            guard seenSongs.insert(id).inserted, !title.isEmpty, !artists.isEmpty,
                  let albumID = songAlbumIDs[id] else { continue }
            songs.append(SongHit(albumID: albumID, title: title, artists: artists))
        }

        AppLog.log(
            "Motion cover search parsed: albums=\(albums.count) songs=\(songs.count)"
        )
        return (albums, songs)
    }

    private static func parseAlbum(_ html: String) -> AlbumPage? {
        guard let sections = sections(from: html) else { return nil }
        guard let header = sections.first(where: {
            (($0["id"] as? String) ?? "").hasPrefix("album-detail-header")
        }).flatMap({ items($0).first }) else { return nil }
        let descriptor = header["contentDescriptor"] as? [String: Any]
        let id = (descriptor?["identifiers"] as? [String: Any])?["storeAdamID"] as? String ?? ""
        let title = header["title"] as? String ?? ""
        let artists = titles(header["subtitleLinks"])
        let trackItems = sections.filter {
            (($0["id"] as? String) ?? "").hasPrefix("track-list")
        }.flatMap(items)
        let tracks: [(String, TimeInterval)] = trackItems.compactMap { item in
            guard let title = item["title"] as? String else { return nil }
            let duration = (item["duration"] as? Double ?? 0) / 1000
            return (title, duration)
        }
        let tall = videoURL(header["tallVideoArtwork"], key: "motionDetailTall")
        let square = videoURL(header["videoArtwork"], key: "motionDetailSquare")
        return AlbumPage(id: id, title: title, artists: artists, tracks: tracks, tallVideo: tall, squareVideo: square)
    }

    private static func videoURL(_ value: Any?, key: String) -> URL? {
        guard let dictionary = (value as? [String: Any])?["dictionary"] as? [String: Any],
              let crops = dictionary[key] as? [String: Any],
              let raw = crops["video"] as? String,
              let url = URL(string: raw),
              url.scheme == "https" else { return nil }
        return url
    }

    private static func sections(from html: String) -> [[String: Any]]? {
        guard let marker = html.range(of: "id=\"serialized-server-data\""),
              let open = html.range(of: ">", range: marker.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex),
              let json = try? JSONSerialization.jsonObject(
                with: Data(html[open.upperBound..<close.lowerBound].utf8)
              ) else { return nil }
        let pages = json as? [[String: Any]] ?? (json as? [String: Any])?["data"] as? [[String: Any]]
        return (pages?.first?["data"] as? [String: Any])?["sections"] as? [[String: Any]]
    }

    private static func items(_ section: [String: Any]) -> [[String: Any]] {
        section["items"] as? [[String: Any]] ?? []
    }

    private static func titles(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }.filter { !$0.isEmpty }
    }

    // MARK: - 文本匹配

    private static func normalized(_ text: String) -> String {
        let lowered = text.lowercased()
        let allowed = lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E80
        }
        return String(allowed.map { Character(String($0)) })
    }

    private static func plainAlbum(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\s*-\s*(single|ep)$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(plainAlbum(lhs))
        let b = normalized(plainAlbum(rhs))
        return !a.isEmpty && a == b
    }

    private static func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs)
        let b = normalized(rhs)
        return !a.isEmpty && (a == b || a.contains(b) || b.contains(a))
    }

    private static func creditsArtist(_ artists: [String], _ target: String) -> Bool {
        let goal = normalized(target)
        guard !goal.isEmpty else { return false }
        return artists.contains { artist in
            let value = normalized(artist)
            return !value.isEmpty && (value == goal || value.contains(goal) || goal.contains(value))
        }
    }

    // MARK: - HLS 下载

    private struct Variant {
        let url: URL
        let width: Int
        let bandwidth: Int
    }

    private static func download(_ videoURL: URL, session: URLSession) async throws -> Data {
        let (masterData, _) = try await session.data(from: videoURL)
        let master = String(decoding: masterData, as: UTF8.self)
        let playlists = try await playlists(from: master, base: videoURL, session: session)
        for playlist in playlists {
            let (map, segments) = try await mediaSegments(from: playlist, session: session)
            var data = Data()
            if let map {
                data.append(try await bytes(from: map, range: nil, session: session))
            }
            for segment in segments {
                if data.count > maximumBytes { break }
                data.append(try await bytes(from: segment.url, range: segment.range, session: session))
            }
            if !data.isEmpty { return data }
        }
        throw MotionCoverError.unavailable
    }

    private static func playlists(from master: String, base: URL, session: URLSession) async throws -> [URL] {
        let lines = master.split(whereSeparator: \.isNewline).map(String.init)
        var variants: [Variant] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var cursor = index + 1
                while cursor < lines.count, lines[cursor].hasPrefix("#") { cursor += 1 }
                if cursor < lines.count,
                   let url = URL(string: lines[cursor], relativeTo: base)?.absoluteURL {
                    let range = attribute("VIDEO-RANGE", in: line) ?? "SDR"
                    let codecs = attribute("CODECS", in: line) ?? ""
                    let width = Int(String(attribute("RESOLUTION", in: line)?.split(separator: "x").first ?? "")) ?? 0
                    let bandwidth = Int(attribute("AVERAGE-BANDWIDTH", in: line) ?? attribute("BANDWIDTH", in: line) ?? "") ?? 0
                    let supportedCodec = codecs.hasPrefix("hvc1") || codecs.hasPrefix("avc1") || codecs.isEmpty
                    if range == "SDR", supportedCodec, width > 0, width <= 1100, bandwidth <= 5_000_000 {
                        variants.append(Variant(url: url, width: width, bandwidth: bandwidth))
                    }
                }
            }
            index += 1
        }
        variants.sort { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            return lhs.bandwidth > rhs.bandwidth
        }
        return variants.map(\.url)
    }

    private struct MediaSegment {
        let url: URL
        let range: ClosedRange<Int>?
    }

    private static func mediaSegments(
        from playlist: URL,
        session: URLSession
    ) async throws -> (map: URL?, segments: [MediaSegment]) {
        let (playlistData, _) = try await session.data(from: playlist)
        let text = String(decoding: playlistData, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        var mapURL: URL?
        var segments: [MediaSegment] = []
        var pendingRange: ClosedRange<Int>?
        var nextOffset = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = quotedAttribute("URI", in: line) {
                    mapURL = URL(string: uri, relativeTo: playlist)?.absoluteURL
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let value = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                let parts = value.split(separator: "@")
                if let length = Int(parts.first ?? ""), length > 0 {
                    let offset = parts.count > 1 ? (Int(parts[1]) ?? 0) : nextOffset
                    pendingRange = offset...(offset + length - 1)
                    nextOffset = offset + length
                }
            } else if !line.hasPrefix("#"), !line.isEmpty {
                guard let url = URL(string: line, relativeTo: playlist)?.absoluteURL else {
                    pendingRange = nil
                    continue
                }
                segments.append(MediaSegment(url: url, range: pendingRange))
                pendingRange = nil
            }
        }
        return (mapURL, segments)
    }

    private static func bytes(
        from url: URL,
        range: ClosedRange<Int>?,
        session: URLSession
    ) async throws -> Data {
        var request = URLRequest(url: url)
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MotionCoverError.unavailable
        }
        return data
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let range = line.range(of: "\(name)=") else { return nil }
        let rest = line[range.upperBound...]
        let end = rest.firstIndex(where: { $0 == "," || $0 == " " }) ?? rest.endIndex
        return String(rest[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func quotedAttribute(_ name: String, in line: String) -> String? {
        guard let start = line.range(of: "\(name)=\"") else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }
}

private enum MotionCoverError: Error {
    case unavailable
}
