import Foundation

// MARK: - 私信（只读）
//
// The cloud does expose private messages, but only through undocumented routes
// that sit behind risk control: the list answers uids and a preview, the
// transcript answers ids and text. This file wires the two read endpoints and
// nothing else — a message that cannot be sent is better than a "send" button
// that always fails.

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
    /// 系统通知折出来的"会话"没有发送通道（notice 不是私信），输入框只给
    /// 真人私信开放。
    var isNotice: Bool = false

    var id: Int64 { userID }
    var updatedDate: Date { Date(timeIntervalSince1970: updatedAt / 1000) }

    var updatedText: String {
        updatedAt > 0 ? OnlineDMFormat.date(updatedDate) : ""
    }

    func named(_ nickname: String, avatarURL: String?) -> OnlineDMSession {
        OnlineDMSession(
            userID: userID,
            nickname: nickname,
            avatarURL: avatarURL ?? self.avatarURL,
            lastMessage: lastMessage,
            updatedAt: updatedAt,
            unreadCount: unreadCount,
            // 不带着它，补全昵称后通知会话会退回 false，点进去走 history
            // 撞 400——这正是"列表有内容、点进去报错"的一类根因。
            isNotice: isNotice
        )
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
    /// The payload's rows are *not* user objects: a row carries `fromUser` /
    /// `toUser` / `user` as plain uids plus `lastMsg` and `lastMsgTime`. The
    /// previous decoder demanded a nested `userId` and therefore dropped every
    /// row, which is why the screen always said "还没有私信".
    func dmSessions(myUserID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMSession] {
        let data = try await weapiData("msg/private/users", body: [
            "limit": limit,
            "offset": offset,
            "total": "true"
        ])
        var sessions = Self.parseDMSessions(from: data, myUserID: myUserID)

        // Names are not in this payload at all, so the first few conversations
        // are resolved to a nickname and avatar. Capped: one detail request per
        // row would be thirty round trips for a screen that is not opened
        // often, and this is the risk-controlled route.
        for index in sessions.indices where sessions[index].nickname.isEmpty {
            guard index < 8 else { break }
            guard let profile = try? await userDetail(userID: sessions[index].userID) else { continue }
            sessions[index] = sessions[index].named(profile.nickname, avatarURL: profile.avatarURL)
        }
        return sessions
    }

    /// Messages exchanged with one user, oldest first.
    ///
    /// 参数严格照 Binaryify 的标准实现：`userId / offset / limit / total`。
    /// 之前额外塞了 `time=-1`（那是 eapi 通道的分页参数），weapi 直接回 400。
    /// `checkCode` 对无 JSON code 的响应放行，所以这里显式校验信封并记录摘要。
    func dmMessages(userID: Int64, limit: Int = 30, offset: Int = 0) async throws -> [OnlineDMMessage] {
        let data = try await weapiAPIData("msg/private/history", body: [
            "userId": userID,
            "limit": limit,
            "offset": offset,
            "total": "true"
        ])

        let preview = String(data: Data(data.prefix(400)), encoding: .utf8) ?? "-"
        AppLog.log("DM history response head: \(preview)")
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw OnlineMusicError.malformedResponse
        }
        if let code = root["code"] as? Int, code != 200, code != 2000 {
            AppLog.log("DM history returned code \(code)")
            throw OnlineMusicError.providerRejected(code)
        }

        let messages = Self.parseDMMessages(from: data)
        if messages.isEmpty {
            AppLog.log("DM history rows did not parse; keys: \(root.keys.sorted().joined(separator: ","))")
        }
        return messages
    }

    /// Sends a text private message to one user.
    ///
    /// weapi `msg/private/send`：`userIds` 是逗号分隔的 uid 字符串（这里只有
    /// 一个），`type` 0 为文本。发送接口受账号风控影响（新号/频繁发送可能被
    /// 拒），失败如实抛给调用方，不做静默重试——私信重发容易造成重复骚扰。
    func sendDM(userID: Int64, content: String) async throws {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        _ = try await weapiData("msg/private/send", body: [
            "type": "0",
            "userIds": String(userID),
            "msg": text
        ])
    }

    /// 系统通知（云贝提醒、音乐人新歌、活动推送…）折成的会话。
    ///
    /// `msg/private/users` 只回**真人私信**；"音乐人新歌"这类来自官方号/系统的
    /// 消息走的是通知通道，要单独拉 `msg/notices`。这个接口分页用 `lasttime`
    /// （-1 表示从头），而且只认明文 `api` 表单——weapi 加密体会被拒。
    func dmNoticeSessions(limit: Int = 30) async throws -> [OnlineDMSession] {
        let data = try await apiData("msg/notices", form: [
            "limit": limit,
            "lasttime": -1
        ])
        let sessions = Self.parseDMNoticeSessions(from: data)
        // 昵称/头像是否为空要从原始行看。截屏里都是"网易云用户"，说明发件人
        // 对象在行里的位置和我们猜的不一样；打一行键名与样例，下一版即可对齐。
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = (root["notices"] as? [[String: Any]]) ?? []
        if let first = rows.first {
            AppLog.log("DM notice row keys: \(first.keys.sorted().joined(separator: ","))")
            let sample = String(describing: first).prefix(600)
            AppLog.log("DM notice row sample: \(sample)")
        }
        if sessions.isEmpty {
            AppLog.log("DM notice rows did not match any known shape; top-level keys: \(root.keys.sorted().joined(separator: ","))")
        }
        return sessions
    }

    // MARK: - 解析
    //
    // These two routes are undocumented and their envelope has moved around
    // (nested `user`, flat `userId`, `msgs` vs `data`), so they are decoded by
    // shape instead of by a strict `Decodable`: one unexpected field used to
    // throw and leave the whole screen empty.

    private static func parseDMSessions(from data: Data, myUserID: Int64) -> [OnlineDMSession] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = arrays(in: root, keys: ["msgs", "sessions", "data", "recentContact"])
        var sessions: [OnlineDMSession] = []
        var seen = Set<Int64>()

        for raw in rows {
            // Older payloads nest the other side under `user`; the current one
            // uses `user` / `fromUser` / `toUser` as plain uids. `noticeAccount`
            // marks rows that come from an official sender (云贝小助手 etc.).
            let nested = ["user", "fromUser", "toUser", "lastMsgUser", "contact", "noticeAccount"]
                .compactMap { raw[$0] as? [String: Any] }
                .first
            guard let uid = counterpartID(raw: raw, nested: nested, myUserID: myUserID),
                  !seen.contains(uid) else { continue }
            seen.insert(uid)

            sessions.append(
                OnlineDMSession(
                    userID: uid,
                    nickname: string(nested?["nickname"]) ?? string(raw["nickname"]) ?? "",
                    avatarURL: string(nested?["avatarUrl"])
                        ?? string(nested?["avatar"])
                        ?? string(raw["avatarUrl"]),
                    lastMessage: lastMessageText(raw),
                    updatedAt: milliseconds(
                        double(raw["lastMsgTime"])
                            ?? double(raw["time"])
                            ?? double(raw["latestMsgTime"])
                            ?? double(raw["updateTime"])
                    ),
                    unreadCount: Int(
                        int64(raw["newMsgCount"])
                            ?? int64(raw["unreadCount"])
                            ?? int64(raw["unread"])
                            ?? 0
                    )
                )
            )
        }

        if sessions.isEmpty, !rows.isEmpty {
            AppLog.log("DM session rows did not match any known shape; keys: \(rows.first?.keys.joined(separator: ",") ?? "-")")
        }
        return sessions.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The uid of the *other* participant in one session row.
    private static func counterpartID(
        raw: [String: Any],
        nested: [String: Any]?,
        myUserID: Int64
    ) -> Int64? {
        // The nested object is a user dict; every known spelling of the uid is
        // tried in order (`id` included — a missing uid field was exactly why
        // whole conversations used to disappear from the list).
        if let nested,
           let uid = int64(nested["userId"])
               ?? int64(nested["uid"])
               ?? int64(nested["id"]),
           uid > 0 {
            return uid
        }
        let candidates = [
            int64(raw["user"]),
            int64(raw["fromUser"]),
            int64(raw["toUser"]),
            int64(raw["lastMsgUserId"]),
            // The uid may also sit one level down as a plain value, e.g.
            // `"fromUser": {…}` alongside `"senderUid": 123`.
            int64(raw["senderUid"]),
            int64(nestedString(raw, "noticeAccount", "userId"))
        ]
        let others = candidates.compactMap { $0 }.filter { $0 > 0 && $0 != myUserID }
        // `user` is the contact on the current payload, so it comes first; the
        // other keys only fill the gap when it is missing.
        return others.first
    }

    /// 通知列表 → 伪会话。一行通知就是一条来自官方号的消息：发件人在
    /// `fromUser` / `user` 里（也可能只有 uid），文本在 `notice` / `msg` /
    /// `content` 里（`notice` 可能是纯文本也可能是嵌套对象）。
    private static func parseDMNoticeSessions(from data: Data) -> [OnlineDMSession] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = arrays(in: root, keys: ["notices", "msgs", "data"])
        var sessions: [OnlineDMSession] = []
        var seen = Set<Int64>()

        for raw in rows {
            // 发件人字段在各版本间变过：对象、纯 uid、顶层 userId 都出现过。
            // 已知拼法全试一遍；命中不了就记下行键名，便于下次从日志里补齐。
            let nested = ["fromUser", "user", "sender", "noticeAccount", "noticeUser", "from", "account"]
                .compactMap { raw[$0] as? [String: Any] }
                .first
            // A loop rather than one long `??` chain: fourteen optional
            // overloads in a single expression made the compiler give up with
            // "unable to type-check this expression in reasonable time".
            guard let uid = noticeSenderID(raw, nested: nested), uid > 0 else { continue }

            let nickname = noticeSenderText(raw, nested: nested, keys: ["nickname", "nickName", "name"])
            let avatar = noticeSenderText(raw, nested: nested, keys: ["avatarUrl", "avatar"])
            // 同一个官方号的多条通知合成一条会话，保留最新那条的文本与时间。
            let time = milliseconds(
                double(raw["time"]) ?? double(raw["noticeTime"]) ?? double(raw["createTime"])
            )
            let text = noticeText(raw)
            if let index = sessions.firstIndex(where: { $0.userID == uid }) {
                if time > sessions[index].updatedAt, !text.isEmpty {
                    sessions[index] = OnlineDMSession(
                        userID: uid,
                        nickname: nickname.isEmpty ? sessions[index].nickname : nickname,
                        avatarURL: avatar ?? sessions[index].avatarURL,
                        lastMessage: text,
                        updatedAt: time,
                        unreadCount: sessions[index].unreadCount,
                        isNotice: true
                    )
                }
                continue
            }
            guard !seen.contains(uid) else { continue }
            seen.insert(uid)
            sessions.append(
                OnlineDMSession(
                    userID: uid,
                    nickname: nickname,
                    avatarURL: avatar,
                    lastMessage: text,
                    updatedAt: time,
                    unreadCount: 0,
                    isNotice: true
                )
            )
        }
        if sessions.isEmpty, !rows.isEmpty {
            AppLog.log("DM notice row keys: \(rows.first?.keys.sorted().joined(separator: ",") ?? "-")")
            if let sample = rows.first {
                AppLog.log("DM notice row sample: \(String(describing: sample).prefix(300))")
            }
        }
        return sessions.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 通知文本。经常是一层 JSON 字符串（`{"msg":"您的情侣会员已过期…",
    /// "pushMerge":…}`），偶尔 `notice` 本身就是对象——两种都要能读。
    private static func noticeText(_ raw: [String: Any]) -> String {
        var text: String?
        if let direct = string(raw["notice"]) {
            text = direct
        } else if let noticeDict = raw["notice"] as? [String: Any] {
            text = string(noticeDict["msg"]) ?? string(noticeDict["text"]) ?? string(noticeDict["content"])
        }
        if text == nil {
            text = string(raw["msg"]) ?? string(raw["content"]) ?? string(raw["text"])
        }
        guard let resolved = text else { return "" }
        return unwrapNoticeText(resolved, depth: 0)
    }

    /// 通知正文经常是 JSON 套 JSON（外层 `{"msg":"{\"msg\":\"会员已过期\"}"}`）。
    /// 一层一层剥到没有 `msg/content/text` 可解为止，避免界面显示原始花括号。
    private static func unwrapNoticeText(_ text: String, depth: Int) -> String {
        guard depth < 4, text.hasPrefix("{"),
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return text
        }
        let inner = string(object["msg"]) ?? string(object["content"]) ?? string(object["text"])
        guard let inner else { return text }
        return unwrapNoticeText(inner, depth: depth + 1)
    }

    private static func parseDMMessages(from data: Data) -> [OnlineDMMessage] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let rows = arrays(in: root, keys: ["msgs", "data", "comments"])
        var messages: [OnlineDMMessage] = []
        var seen = Set<Int64>()

        for raw in rows {
            guard let content = messageText(raw), !content.isEmpty else { continue }
            let time = milliseconds(double(raw["time"]) ?? double(raw["createTime"]))
            let from = messageSenderID(raw)
            let rawID = int64(raw["id"]) ?? int64(raw["msgId"])
            if let rawID, seen.contains(rawID) { continue }
            if let rawID { seen.insert(rawID) }
            messages.append(
                OnlineDMMessage(
                    messageID: rawID ?? Int64((time * 1000).rounded()),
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
        var text: String?
        if let direct = string(raw["lastMsg"]) {
            text = direct
        } else if let nested = raw["lastMsg"] as? [String: Any] {
            text = string(nested["msg"]) ?? string(nested["text"])
        }
        if text == nil {
            text = string(raw["msg"]) ?? string(raw["lastMessage"])
        }
        guard let resolved = text else { return "" }
        // 列表预览里 `lastMsg` 常是 `{"msg":"会员已过期…"}` 这样的 JSON 串，
        // 直接显示就是截屏里的原始花括号。复用通知正文的逐层解包。
        return unwrapNoticeText(resolved, depth: 0)
    }

    /// Text of a message row. Non-text messages (shared songs, playlists) carry
    /// a dictionary here and are skipped rather than shown as JSON.
    private static func messageText(_ raw: [String: Any]) -> String? {
        if let text = string(raw["msg"]) { return text }
        if let nested = raw["msg"] as? [String: Any] {
            return string(nested["msg"]) ?? string(nested["text"]) ?? string(nested["content"])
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

    /// `raw[outerKey][innerKey]` 的安全取值：通知行的官方号对象就用这个读。
    private static func nestedString(_ raw: [String: Any], _ outerKey: String, _ innerKey: String) -> String? {
        guard let dict = raw[outerKey] as? [String: Any] else { return nil }
        return string(dict[innerKey])
    }

    /// 同上，取整数 uid。
    private static func nestedInt(_ raw: [String: Any], _ outerKey: String, _ innerKey: String) -> Int64? {
        guard let dict = raw[outerKey] as? [String: Any] else { return nil }
        return int64(dict[innerKey]) ?? int64(dict["uid"]) ?? int64(dict["id"])
    }

    /// First non-empty text for the given keys, inside the sender object first
    /// and then at the row's top level (including the nested notice account).
    private static func noticeSenderText(
        _ raw: [String: Any],
        nested: [String: Any]?,
        keys: [String]
    ) -> String {
        if let nested {
            for key in keys {
                if let value = string(nested[key]) { return value }
            }
        }
        for outer in ["noticeAccount", "fromUser", "user", "sender", "noticeUser"] {
            guard let dict = raw[outer] as? [String: Any] else { continue }
            for key in keys {
                if let value = string(dict[key]) { return value }
            }
        }
        // 平铺字段：不同版本的通知会把发件人详情直接摊在行上。
        for key in keys {
            if let value = string(raw[key]) { return value }
        }
        for key in ["senderNickname", "fromUserName", "nick", "userName"] {
            if let value = string(raw[key]) { return value }
        }
        return ""
    }

    /// Sender uid of a message row. Split into statements for the same reason
    /// as `noticeSenderID` — a long `??` chain here also times out the checker.
    private static func messageSenderID(_ raw: [String: Any]) -> Int64 {
        for key in ["from", "fromUserId", "userId", "uid", "fromUser"] {
            if let value = int64(raw[key]) { return value }
        }
        for container in ["fromUser", "user"] {
            guard let dict = raw[container] as? [String: Any] else { continue }
            for key in ["userId", "uid", "id"] {
                if let value = int64(dict[key]) { return value }
            }
        }
        return 0
    }

    /// Sender uid of a notice row, tried in the order the平台 has shipped them.
    /// Each lookup is its own statement so the type checker never sees a single
    /// expression with a dozen `??` operators.
    private static func noticeSenderID(
        _ raw: [String: Any],
        nested: [String: Any]?
    ) -> Int64? {
        if let nested {
            for key in ["userId", "uid", "id", "user"] {
                if let value = int64(nested[key]), value > 0 { return value }
            }
        }
        for key in [
            "userId", "uid", "userID", "fromUserId", "senderId", "senderUid",
            "fromUser", "user", "from", "account"
        ] {
            if let value = int64(raw[key]), value > 0 { return value }
        }
        return nestedInt(raw, "noticeAccount", "userId")
    }

    private static func int64(_ value: Any?) -> Int64? {        switch value {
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
    /// 真人私信（`msg/private/users`）与系统通知（`msg/notices`，云贝提醒、
    /// 音乐人新歌、活动推送都在这里）合并成一份会话列表，按时间倒序。通知
    /// 接口失败不致命——之前只拉私信，于是整个列表只剩"云贝小助手"。
    ///
    /// Throws with the server's own reason on failure: the route is
    /// undocumented, so a "could not load" without detail would be
    /// indistinguishable from a broken build.
    func dmSessions() async throws -> [OnlineDMSession] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        let private_ = try await contentAPI.dmSessions(myUserID: contentAccount?.userID ?? 0)
        var sessions = private_
        if let notices = try? await contentAPI.dmNoticeSessions() {
            for notice in notices {
                if let index = sessions.firstIndex(where: { $0.userID == notice.userID }) {
                    if notice.updatedAt > sessions[index].updatedAt {
                        sessions[index] = notice
                    }
                } else {
                    sessions.append(notice)
                }
            }
            sessions.sort { $0.updatedAt > $1.updatedAt }
        }
        return sessions
    }

    func dmMessages(userID: Int64) async throws -> [OnlineDMMessage] {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        return try await contentAPI.dmMessages(userID: userID)
    }

    /// 发送一条文本私信。真人私信会话才开放输入框；系统通知没有发送通道。
    func sendDM(_ content: String, userID: Int64) async throws {
        guard let contentAPI else { throw OnlineMusicError.notConfigured }
        try await contentAPI.sendDM(userID: userID, content: content)
    }
}
