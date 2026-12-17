import Foundation

// MARK: - 首页货架模型

struct OnlineBanner: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var imageURL: URL?
    var targetURL: URL?
    /// targetId / targetType 与网易云官方语义一致：1000 是歌单，3000 是网页活动。
    var targetID: String?
    var targetType: Int?
}

struct OnlineAlbumSummary: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var name: String
    var artist: String
    var coverURL: URL?
    var trackCount: Int
}

struct OnlineChart: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var coverURL: URL?
    var updateFrequency: String
}

extension OnlineChart {
    var subtitle: String {
        updateFrequency.isEmpty ? "排行榜" : updateFrequency
    }
}

// MARK: - 货架接口
//
// 这些接口都是网易云公开的浏览接口，鉴权与取流共用同一套 cookie / weapi 通道。
// 用 JSONSerialization 做宽松解析：任一字段缺失只丢那一条，不让整块货架消失。

extension NeteaseMusicProvider {
    /// 网易云自家的动态封面。Apple Music 没有可用 motion video 时兜底。
    ///
    /// 这个接口走 eapi，body 键是 `songId`；返回 `data.videoPlayUrl`。
    func dynamicCoverURL(externalID: String) async throws -> URL? {
        let data = try await eapiData(
            "/api/songplay/dynamic-cover",
            body: ["songId": externalID],
            e_r: false
        )
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OnlineMusicError.malformedResponse
        }
        let payload = object["data"] as? [String: Any]
        let raw = payload?["videoPlayUrl"] as? String
            ?? payload?["url"] as? String
            ?? object["videoPlayUrl"] as? String
            ?? object["url"] as? String
        guard let raw, !raw.isEmpty, let url = URL(string: raw), url.scheme == "http" || url.scheme == "https" else {
            return nil
        }
        return url
    }


    func homeBanners() async throws -> [OnlineBanner] {
        let root = try await browseData("v2/banner/get", query: ["clientType": "iphone"])
        let items = root["banners"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = stringValue(item["bannerId"]) ?? stringValue(item["targetId"]) else { return nil }
            let title = stringValue(item["typeTitle"]) ?? stringValue(item["title"]) ?? ""
            let image = stringValue(item["pic"]) ?? stringValue(item["imageUrl"])
            let target = stringValue(item["url"]) ?? stringValue(item["targetUrl"])
            return OnlineBanner(
                id: id,
                title: title,
                imageURL: httpsURL(image),
                targetURL: target.flatMap(URL.init(string:))?.upgradedToHTTPS,
                targetID: stringValue(item["targetId"]),
                targetType: (item["targetType"] as? Int) ?? Int(stringValue(item["targetType"]) ?? "")
            )
        }
    }

    func newAlbums(limit: Int = 12) async throws -> [OnlineAlbumSummary] {
        let root = try await browseData("album/new", query: ["area": "ALL", "limit": "\(limit)"])
        let items = root["albums"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = stringValue(item["id"]) else { return nil }
            let name = stringValue(item["name"]) ?? ""
            let artist = stringValue(item["artistName"])
                ?? ((item["artists"] as? [[String: Any]])?.compactMap { stringValue($0["name"]) }.joined(separator: " / ") ?? "")
            return OnlineAlbumSummary(
                id: id,
                name: name.isEmpty ? "未命名专辑" : name,
                artist: artist.isEmpty ? "未知歌手" : artist,
                coverURL: httpsURL(stringValue(item["picUrl"]) ?? stringValue(item["blurPicUrl"])),
                trackCount: (item["size"] as? Int) ?? 0
            )
        }
    }

    func toplists() async throws -> [OnlineChart] {
        let root = try await browseData("toplist/detail")
        let items = root["list"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = stringValue(item["id"]) else { return nil }
            let name = stringValue(item["name"]) ?? ""
            guard !name.isEmpty else { return nil }
            return OnlineChart(
                id: id,
                name: name,
                coverURL: httpsURL(stringValue(item["coverImgUrl"])),
                updateFrequency: stringValue(item["updateFrequency"]) ?? ""
            )
        }
    }

    func topArtists(limit: Int = 12) async throws -> [OnlineArtist] {
        let root = try await browseData("artist/top", query: ["limit": "\(limit)", "offset": "0"])
        let items = root["artists"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = stringValue(item["id"]) else { return nil }
            let name = stringValue(item["name"]) ?? ""
            guard !name.isEmpty else { return nil }
            return OnlineArtist(
                providerID: "netease",
                externalID: id,
                name: name,
                avatarURL: httpsURL(stringValue(item["picUrl"]) ?? stringValue(item["img1v1Url"]))
            )
        }
    }

    func albumTracks(albumID: String) async throws -> [OnlineTrack] {
        let root = try await browseData("v1/album/\(albumID)")
        let items = root["songs"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = stringValue(item["id"]) else { return nil }
            let title = stringValue(item["name"]) ?? ""
            guard !title.isEmpty else { return nil }
            let artists = (item["ar"] as? [[String: Any]])?.compactMap { stringValue($0["name"]) }.joined(separator: " / ")
                ?? stringValue(item["artistName"]) ?? ""
            let album = item["al"] as? [String: Any]
            let albumName = album.flatMap { stringValue($0["name"]) } ?? ""
            let cover = album.flatMap { stringValue($0["picUrl"]) }
            let durationMs = (item["dt"] as? Double) ?? Double((item["dt"] as? Int) ?? 0)
            return OnlineTrack(
                providerID: "netease",
                externalID: id,
                title: title,
                artist: artists,
                album: albumName,
                duration: durationMs / 1000,
                artworkURL: httpsURL(cover)
            )
        }
    }

    func hotPlaylists(limit: Int = 12) async throws -> [NeteasePlaylist] {
        let root = try await browseData("playlist/list", query: ["cat": "全部", "limit": "\(limit)", "offset": "0", "order": "hot"])
        let items = root["playlists"] as? [[String: Any]] ?? []
        return items.compactMap { playlist(from: $0) }
    }

    func categoryPlaylists(category: String, limit: Int = 30) async throws -> [NeteasePlaylist] {
        let root = try await browseData(
            "playlist/list",
            query: ["cat": category, "limit": "\(limit)", "offset": "0", "order": "hot"]
        )
        let items = root["playlists"] as? [[String: Any]] ?? []
        return items.compactMap { playlist(from: $0) }
    }

    private func playlist(from item: [String: Any]) -> NeteasePlaylist? {
        guard let id = stringValue(item["id"]) else { return nil }
        let name = stringValue(item["name"]) ?? ""
        guard !name.isEmpty else { return nil }
        return NeteasePlaylist(
            id: id,
            name: name,
            coverURL: httpsURL(stringValue(item["coverImgUrl"]) ?? stringValue(item["picUrl"])),
            trackCount: (item["trackCount"] as? Int) ?? (item["playCount"] as? Int) ?? 0,
            creatorID: (item["userId"] as? Int64) ?? 0,
            isOwned: false
        )
    }

    private func browseData(
        _ path: String,
        query: [String: String] = [:]
    ) async throws -> [String: Any] {
        guard var components = URLComponents(
            string: "\(baseURL.absoluteString)/api/\(path)"
        ) else { throw OnlineMusicError.notConfigured }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw OnlineMusicError.notConfigured }
        let data = try await http.data(for: url, headers: headers)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OnlineMusicError.malformedResponse
        }
        if let code = object["code"] as? Int, code != 200, code != 2000 {
            throw OnlineMusicError.providerRejected(code)
        }
        return object
    }

    private func stringValue(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private func httpsURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        return URL(string: raw)?.upgradedToHTTPS
    }
}
