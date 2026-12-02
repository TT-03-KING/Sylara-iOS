import SwiftUI

/// Private messages, read-only.
///
/// The send route needs a verification step the app cannot complete, so this
/// screen says so up front instead of offering a composer that would always
/// fail. Reading is attempted for real: if the server refuses, the page shows
/// the server's own reason.
struct OnlineMessagesView: View {
    @Environment(OnlineMusicService.self) private var online

    @State private var sessions: [OnlineDMSession] = []
    @State private var errorMessage: String?
    @State private var isLoading = true

    var body: some View {
        List {
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .plainRow()
            }
            ForEach(sessions) { session in
                NavigationLink {
                    OnlineConversationView(session: session)
                } label: {
                    HStack(spacing: Sp.s) {
                        RemoteAvatar(urlString: session.avatarURL, side: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(session.nickname.isEmpty ? "网易云用户" : session.nickname)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Text(session.updatedText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(session.lastMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .plainRow()
            }
            if sessions.isEmpty, !isLoading, errorMessage == nil {
                Text("还没有私信")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .plainRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background { PageBackgroundLayer() }
        .pageNavigationBar()
        .navigationTitle("私信")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            sessions = try await online.dmSessions()
        } catch {
            errorMessage = "私信列表读取失败：\(error.localizedDescription)"
        }
        isLoading = false
    }
}

/// One conversation, newest message at the bottom.
struct OnlineConversationView: View {
    let session: OnlineDMSession

    @Environment(OnlineMusicService.self) private var online

    @State private var messages: [OnlineDMMessage] = []
    @State private var errorMessage: String?
    @State private var isLoading = true
    @State private var draft = ""
    @State private var isSending = false
    @State private var sendError: String?

    private var myUserID: Int64 {
        online.contentAccount?.userID ?? 0
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Sp.s) {
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(Sp.l)
                    } else if messages.isEmpty, !isLoading,
                              !(session.isNotice && !session.lastMessage.isEmpty) {
                        Text("这段对话没有可显示的内容")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(Sp.l)
                    }
                    ForEach(messages) { message in
                        bubble(message)
                            .id(message.id)
                    }
                    // 通知会话没有私信历史（msg/private/history 对官方号是空的），
                    // 把列表里那条通知文本摆进来，页不至于一片空白。
                    if messages.isEmpty, !isLoading, errorMessage == nil,
                       session.isNotice, !session.lastMessage.isEmpty {
                        bubble(
                            OnlineDMMessage(
                                messageID: -1,
                                fromUserID: session.userID,
                                content: session.lastMessage,
                                time: session.updatedAt
                            )
                        )
                    }
                    Color.clear
                        .frame(height: 1)
                        .id(DMBottomAnchor())
                }
                .padding(.horizontal, Sp.playerGutter)
                .padding(.vertical, Sp.m)
                // 底部留出发送栏 + 播放条的高度：发送栏是浮层，不占安全区。
                .padding(
                    .bottom,
                    session.isNotice
                        ? LayoutMetrics.miniPlayerTotalHeight
                        : LayoutMetrics.miniPlayerTotalHeight + Sp.s + 64
                )
            }
            .onChange(of: messages.count) { _, _ in
                proxy.scrollTo(DMBottomAnchor(), anchor: .bottom)
            }
            .task {
                await load()
                proxy.scrollTo(DMBottomAnchor(), anchor: .bottom)
            }
        }
        // 浮层而不是 safeAreaInset：迷你播放条在 RootView 里也是浮在内容上的，
        // 用安全区叠在这里会被它压住（真机上验证过），改用与多选操作条同一套
        // "浮层 + 手动让位"。
        .overlay(alignment: .bottom) {
            if !session.isNotice {
                composer
            }
        }
        .background { PageBackgroundLayer() }
        .pageNavigationBar()
        .navigationTitle(session.nickname.isEmpty ? "对话" : session.nickname)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 发送栏。文字输入 + 纸飞机；失败的消息从列表撤回并把草稿还回来。
    private var composer: some View {
        VStack(spacing: Sp.xs) {
            if let sendError {
                Text(sendError)
                    .font(Ty.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Sp.s) {
                TextField("发消息…", text: $draft, axis: .vertical)
                    .font(.subheadline)
                    .lineLimit(1...4)
                Button {
                    Task { await send() }
                } label: {
                    if isSending {
                        ProgressView()
                    } else {
                        Image(systemName: "paperplane.fill")
                            .foregroundStyle(.tint)
                    }
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
            }
            .padding(.horizontal, Sp.m)
            .padding(.vertical, Sp.s)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
        }
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, Sp.xs)
        .padding(.bottom, LayoutMetrics.miniPlayerTotalHeight + Sp.s)
    }

    private func send() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !isSending else { return }
        // 乐观上屏：气泡先出现，服务器拒绝才撤回。私信不做自动重试。
        let now = Date().timeIntervalSince1970 * 1000
        let pending = OnlineDMMessage(
            messageID: Int64(now),
            fromUserID: myUserID,
            content: content,
            time: now
        )
        messages.append(pending)
        draft = ""
        sendError = nil
        isSending = true
        defer { isSending = false }
        do {
            try await online.sendDM(content, userID: session.userID)
        } catch {
            if let index = messages.firstIndex(where: { $0.id == pending.id }) {
                messages.remove(at: index)
            }
            draft = content
            sendError = "发送失败：\(error.localizedDescription)"
        }
    }

    private func bubble(_ message: OnlineDMMessage) -> some View {
        let mine = message.fromUserID == myUserID
        return HStack {
            if mine { Spacer(minLength: Sp.xxl) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                Text(message.content)
                    .font(.subheadline)
                    .padding(.horizontal, Sp.m)
                    .padding(.vertical, Sp.s)
                    .background(
                        mine ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous)
                    )
                    .foregroundStyle(mine ? Color.white : Color.primary)
                Text(message.dateText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !mine { Spacer(minLength: Sp.xxl) }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            // The parser hands back oldest first, which is the order a
            // transcript reads in.
            messages = try await online.dmMessages(userID: session.userID)
        } catch {
            errorMessage = "消息读取失败：\(error.localizedDescription)"
        }
        isLoading = false
    }
}

private extension View {
    /// A row with no card behind it: this screen sits on the page background,
    /// and a translucent white pill per row broke it into floating fragments.
    func plainRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: Sp.xs, leading: Sp.gutter, bottom: Sp.xs, trailing: Sp.gutter))
    }
}

/// 会话底部的锚点：发消息/进页面后把滚动条拉到最新一条。
private struct DMBottomAnchor: Hashable {}
