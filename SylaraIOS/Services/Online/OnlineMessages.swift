import Foundation

// MARK: - 私信（只读）
//
// The cloud does expose private messages, but only through undocumented routes
// that sit behind risk control: reading sometimes answers, sending almost
// always asks for a verification step the app cannot complete. This file wires
// the two read endpoints and nothing else — a message that cannot be sent is
// better than a "send" button that always fails.

/// One conversation, as the session list reports it.
struct OnlineDMSession: Identifiable, Equatable {
    /// The other side's uid.
    let userID: Int64
    let nickname: String
    let avatarURL: String?
    let lastMessage: String
    /// Milliseconds since 1970.
    let updatedAt: Double
    let unreadCount: Int

    var id: Int64 { userID }
    var updatedDate: Date { Date(timeIntervalSince1970: updatedAt / 1000) }

    var updatedText: String {
        OnlineDMFormat.date(updatedDate)
    }
}

struct OnlineDMMessage: Identifiable, Equatable {
    let messageID: Int64
    let fromUserID: Int64
    let content: String
    /// Milliseconds since 1970.
    let time: Double

    var id: Int64 { messageID }
    var date: Date { Date(timeIntervalSince1970: time / 1000) }
    var dateText: String { OnlineDMFormat.date(date) }
}

enum OnlineDMFormat {
    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    static func date(_ value: Date) -> String {
        formatter.string(from: value)
    }
}

extension NeteaseMusicProvider {
    /// The conversation list.
    func dmSessions(limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMSession] {
        let data = try await weapiData("msg/private/users", body: [
            "limit": limit,
            "offset": offset
        ])
        let response = try decode(DMSessionsResponse.self, from: data)
        let sessions = response.msgs ?? []
        return sessions.compactMap { raw in
            guard let user = raw.user ?? raw.fromUser, let uid = user.userId else { return nil }
            return OnlineDMSession(
                userID: uid,
                nickname: user.nickname ?? "",
                avatarURL: user.avatarUrl,
                lastMessage: raw.lastMsg ?? raw.msg ?? "",
                updatedAt: raw.time ?? raw.latestMsgTime ?? 0,
                unreadCount: raw.unreadCount ?? 0
            )
        }
    }

    /// Messages exchanged with one user, newest first as the endpoint returns.
    func dmMessages(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMMessage] {
        let data = try await weapiData("msg/private", body: [
            "uid": userID,
            "limit": limit,
            "offset": offset
        ])
        let response = try decode(DMMessagesResponse.self, from: data)
        return (response.msgs ?? []).compactMap { raw in
            guard let content = raw.msg, !content.isEmpty else { return nil }
            return OnlineDMMessage(
                messageID: raw.id ?? Int64(raw.time ?? 0),
                fromUserID: raw.fromUser?.userId ?? raw.from ?? 0,
                content: content,
                time: raw.time ?? 0
            )
        }
    }

    private struct DMUser: Decodable {
        let userId: Int64?
        let nickname: String?
        let avatarUrl: String?
    }

    private struct DMSessionPayload: Decodable {
        let user: DMUser?
        let fromUser: DMUser?
        let lastMsg: String?
        let msg: String?
        let time: Double?
        let latestMsgTime: Double?
        let unreadCount: Int?
    }

    private struct DMSessionsResponse: Decodable {
        let msgs: [DMSessionPayload]?
    }

    private struct DMMessagePayload: Decodable {
        let id: Int64?
        let fromUser: DMUser?
        let from: Int64?
        let msg: String?
        let time: Double?
    }

    private struct DMMessagesResponse: Decodable {
        let msgs: [DMMessagePayload]?
    }
}

extension OnlineMusicService {
    /// The signed-in account's private-message conversations.
    ///
    /// Throws with the server's own reason on failure: the route is
    /// undocumented, so a "could not load" without detail would be
    /// indistinguishable from a broken build.
    func dmSessions() async throws -> [OnlineDMSession] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.dmSessions()
    }

    func dmMessages(userID: Int64) async throws -> [OnlineDMMessage] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.dmMessages(userID: userID)
    }
}
