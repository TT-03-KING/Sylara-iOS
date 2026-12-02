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
        updatedAt > 0 ? OnlineDMFormat.date(updatedDate) : ""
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
    ///
    /// `total` is what the official client sends; without it the route answers
    /// an empty `msgs` array rather than an error, which looked exactly like
    /// "this account has no messages".
    func dmSessions(limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMSession] {
        let data = try await weapiData("msg/private/users", body: [
            "limit": limit,
            "offset": offset,
            "total": "true"
        ])
        return Self.parseDMSessions(from: data)
    }

    /// Messages exchanged with one user, oldest first.
    ///
    /// This is `msg/private/history`, not `msg/private`: the latter is not a
    /// route on the platform, so it answered with a redirect page that decoded
    /// to nothing.
    func dmMessages(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMMessage] {
        let data = try await weapiData("msg/private/history", body: [
            "userId": userID,
            "limit": limit,
            "offset": offset,
            "total": "true"
        ])
        return Self.parseDMMessages(from: data)
    }

    // MARK: - 解析
    //
    // These two routes are undocumented and their envelope has moved around
    // (nested `user`, flat `userId`, `msgs` vs `data`), so they are decoded by
    // shape instead of by a strict `Decodable`: one unexpected field used to
    // throw and leave the whole screen empty.

    private static func parseDMSessions(from data: Data) -> [OnlineDMSession] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = arrays(in: root, keys: ["msgs", "sessions", "data", "recentContact"])
        var sessions: [OnlineDMSession] = []
        var seen = Set<Int64>()

        for raw in rows {
            // The other participant is sometimes nested under a key, sometimes
            // flattened onto the row itself.
            var nested: [String: Any]?
            for key in ["user", "fromUser", "toUser", "lastMsgUser", "contact"] {
                if let value = raw[key] as? [String: Any] {
                    nested = value
                    break
                }
            }

            let user = nested ?? raw
            guard let uid = int64(user["userId"])
                    ?? int64(user["uid"])
                    ?? int64(raw["userId"])
                    ?? int64(raw["uid"]),
                  uid > 0,
                  !seen.contains(uid) else { continue }
            seen.insert(uid)

            sessions.append(
                OnlineDMSession(
                    userID: uid,
                    nickname: string(user["nickname"])
                        ?? string(user["userName"])
                        ?? string(raw["nickname"])
                        ?? "",
                    avatarURL: string(user["avatarUrl"])
                        ?? string(user["avatar"])
                        ?? string(raw["avatarUrl"]),
                    lastMessage: lastMessageText(raw),
                    updatedAt: milliseconds(
                        double(raw["time"])
                            ?? double(raw["lastMsgTime"])
                            ?? double(raw["latestMsgTime"])
                            ?? double(raw["updateTime"])
                    ),
                    unreadCount: Int(int64(raw["unreadCount"]) ?? int64(raw["unread"]) ?? 0)
                )
            )
        }

        if sessions.isEmpty, !rows.isEmpty {
            AppLog.log("DM session rows did not match any known shape; keys: \(rows.first?.keys.joined(separator: ",") ?? "-")")
        }
        return sessions.sorted { $0.updatedAt > $1.updatedAt }
    }

    private static func parseDMMessages(from data: Data) -> [OnlineDMMessage] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = arrays(in: root, keys: ["msgs", "data", "comments"])
        var messages: [OnlineDMMessage] = []
        var seen = Set<Int64>()

        for raw in rows {
            guard let content = messageText(raw), !content.isEmpty else { continue }
            let time = milliseconds(double(raw["time"]) ?? double(raw["createTime"]))
            let from = int64(raw["from"])
                ?? int64(raw["fromUserId"])
                ?? int64((raw["fromUser"] as? [String: Any])?["userId"])
                ?? int64((raw["user"] as? [String: Any])?["userId"])
                ?? 0
            let id = int64(raw["id"])
                ?? int64(raw["msgId"])
                ?? Int64(time)
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            messages.append(
                OnlineDMMessage(
                    messageID: id,
                    fromUserID: from,
                    content: content,
                    time: time
                )
            )
        }
        return messages.sorted { $0.time < $1.time }
    }

    /// Finds the first array of rows anywhere in the envelope. The history
    /// route occasionally wraps its list in `data`, so one level of nesting is
    /// followed; the last resort is any array of objects in the response, which
    /// keeps the screen working if the key is renamed.
    private static func arrays(in root: [String: Any], keys: [String]) -> [[String: Any]] {
        for key in keys {
            if let rows = root[key] as? [[String: Any]] { return rows }
            if let nested = root[key] as? [String: Any] {
                for inner in keys {
                    if let rows = nested[inner] as? [[String: Any]] { return rows }
                }
            }
        }
        if let fallback = root.values
            .compactMap({ $0 as? [[String: Any]] })
            .first(where: { !$0.isEmpty }) {
            return fallback
        }
        return []
    }

    private static func lastMessageText(_ raw: [String: Any]) -> String {
        if let text = string(raw["lastMsg"]) { return text }
        if let nested = raw["lastMsg"] as? [String: Any],
           let text = string(nested["msg"]) ?? string(nested["text"]) {
            return text
        }
        return string(raw["msg"]) ?? string(raw["lastMessage"]) ?? ""
    }

    /// Text of a message row. Non-text messages (shared songs, playlists) carry
    /// a dictionary here and are skipped rather than shown as JSON.
    private static func messageText(_ raw: [String: Any]) -> String? {
        if let text = string(raw["msg"]) { return text }
        if let nested = raw["msg"] as? [String: Any] {
            return string(nested["msg"]) ?? string(nested["text"])
        }
        return string(raw["text"]) ?? string(raw["content"])
    }

    private static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return text.isEmpty ? nil : text
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let text as String:
            return Double(text)
        default:
            return nil
        }
    }

    private static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber:
            return number.int64Value
        case let text as String:
            return Int64(text)
        default:
            return nil
        }
    }

    /// Timestamps arrive in milliseconds on these routes, but a seconds value
    /// (ten digits) has been seen too. Anything shorter than 1970-in-ms is
    /// treated as seconds so the list does not read "1970年1月1日".
    private static func milliseconds(_ value: Double?) -> Double {
        guard let value, value > 0 else { return 0 }
        return value < 10_000_000_000 ? value * 1000 : value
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
