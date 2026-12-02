import Foundation

// MARK: - 评论模型
//
// Shapes mirror the cloud comments endpoints (weapi `v1/resource/comments/...`).
// The decoders are deliberately forgiving: the API omits fields freely, and a
// comment list that half-decoded would read as a server outage.

/// Hot / latest selection for a song's comment list.
enum OnlineCommentSort: String, CaseIterable, Identifiable {
    case hot
    case latest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hot: return "热门"
        case .latest: return "最新"
        }
    }
}

/// One comment under a song.
struct OnlineComment: Identifiable, Equatable, Decodable {
    let commentID: Int
    let userID: Int
    let nickname: String
    let avatarURL: String?
    let content: String
    /// Milliseconds since 1970, as the endpoint reports.
    let time: Double
    /// Mutable so the like button can bump the count on screen immediately.
    var likedCount: Int
    var liked: Bool
    /// The short quoted replies shown under a comment, newest first.
    let replies: [OnlineCommentReply]

    var id: Int { commentID }
    var date: Date { Date(timeIntervalSince1970: time / 1000) }

    /// Chinese date, e.g. "2024年10月17日". Formatted explicitly instead of
    /// `.formatted(.dateTime...)`, which followed the device locale and printed
    /// English ("Oct 17, 2024") on an English-configured phone.
    var dateText: String {
        Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()
}

struct OnlineCommentReply: Equatable {
    let nickname: String
    let content: String
}

struct OnlineCommentsPage: Equatable {
    let comments: [OnlineComment]
    let hotComments: [OnlineComment]
    let total: Int?
    let hasMore: Bool

    /// The rows to show for a sort choice. The hot endpoint returns the same
    /// payload as the latest one, with `hotComments` filled; using `items(for:)`
    /// keeps one endpoint serving both tabs.
    func items(for sort: OnlineCommentSort) -> [OnlineComment] {
        sort == .hot ? hotComments : comments
    }
}

extension OnlineComment {
    private enum Keys: String, CodingKey {
        case commentId, user, content, time, likedCount, liked, beReplied
    }

    private struct Author: Decodable {
        let userId: Int?
        let nickname: String?
        let avatarUrl: String?
    }

    private struct ReplyPayload: Decodable {
        let user: Author?
        let content: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        commentID = (try? c.decode(Int.self, forKey: .commentId)) ?? 0
        let author = (try? c.decodeIfPresent(Author.self, forKey: .user)) ?? nil
        userID = author?.userId ?? 0
        nickname = author?.nickname ?? "网易云用户"
        avatarURL = author?.avatarUrl
        content = (try? c.decodeIfPresent(String.self, forKey: .content)) ?? ""
        time = (try? c.decodeIfPresent(Double.self, forKey: .time)) ?? 0
        likedCount = (try? c.decodeIfPresent(Int.self, forKey: .likedCount)) ?? 0
        liked = (try? c.decodeIfPresent(Bool.self, forKey: .liked)) ?? false
        let rawReplies = (try? c.decodeIfPresent([ReplyPayload].self, forKey: .beReplied)) ?? []
        replies = rawReplies.compactMap {
            guard let content = $0.content, !content.isEmpty else { return nil }
            return OnlineCommentReply(nickname: $0.user?.nickname ?? "", content: content)
        }
    }
}

extension OnlineCommentsPage: Decodable {
    private enum Keys: String, CodingKey {
        case comments, hotComments, total, more, hasMore
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        comments = (try? c.decodeIfPresent([OnlineComment].self, forKey: .comments)) ?? []
        hotComments = (try? c.decodeIfPresent([OnlineComment].self, forKey: .hotComments)) ?? []
        total = try? c.decodeIfPresent(Int.self, forKey: .total)
        hasMore = ((try? c.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? false)
            || ((try? c.decodeIfPresent(Bool.self, forKey: .more)) ?? false)
    }
}

// MARK: - Provider 调用

extension NeteaseMusicProvider {
    /// Comments under a song. Thread ids use the `R_SO_4_` prefix, the shape
    /// every cloud comment route expects.
    ///
    /// The hot variant returns the same payload as the latest one with
    /// `hotComments` filled; `beforeTime` pages the latest list, which only
    /// supports cursor paging.
    func comments(
        trackID: String,
        sort: OnlineCommentSort,
        offset: Int = 0,
        beforeTime: Double = 0,
        limit: Int = 20
    ) async throws -> OnlineCommentsPage {
        let resource = "R_SO_4_\(trackID)"
        let path = sort == .hot
            ? "v1/resource/hotcomments/\(resource)"
            : "v1/resource/comments/\(resource)"
        let data = try await weapiData(
            path,
            body: [
                "rid": trackID,
                "offset": offset,
                "limit": limit,
                "beforeTime": beforeTime
            ],
            cacheBust: true
        )
        return try decode(OnlineCommentsPage.self, from: data)
    }

    /// Likes or unlikes a comment.
    func likeComment(trackID: String, commentID: Int, like: Bool) async throws {
        _ = try await weapiData(
            "v1/comment/\(like ? "like" : "unlike")",
            body: [
                "threadId": "R_SO_4_\(trackID)",
                "commentId": commentID
            ]
        )
    }

    /// Posts a comment, or a reply when `replyingTo` is given.
    func sendComment(trackID: String, content: String, replyingTo commentID: Int? = nil) async throws {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var body: [String: Any] = [
            "threadId": "R_SO_4_\(trackID)",
            "content": text
        ]
        if let commentID {
            body["commentId"] = commentID
        }
        _ = try await eapiData(
            commentID == nil ? "/api/resource/comments/add" : "/api/resource/comments/reply",
            body: body
        )
    }

    /// Deletes the signed-in account's own comment.
    func deleteComment(trackID: String, commentID: Int) async throws {
        _ = try await eapiData(
            "/api/resource/comments/delete",
            body: [
                "threadId": "R_SO_4_\(trackID)",
                "commentId": commentID
            ]
        )
    }
}
