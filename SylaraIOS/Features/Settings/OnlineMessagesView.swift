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
            // The read-only note is a caption, not a card: a translucent panel
            // here read as another conversation row.
            Text("只能查看，暂不支持发送：网易云的发送接口需要额外验证，接入会变成点了没反应的按钮。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .plainRow()
                .padding(.top, Sp.s)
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

    private var myUserID: Int64 {
        online.contentAccount?.userID ?? 0
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: Sp.s) {
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(Sp.l)
                } else if messages.isEmpty, !isLoading {
                    Text("这段对话没有可显示的内容")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(Sp.l)
                }
                ForEach(messages) { message in
                    bubble(message)
                }
            }
            .padding(.horizontal, Sp.playerGutter)
            .padding(.vertical, Sp.m)
        }
        .background { PageBackgroundLayer() }
        .pageNavigationBar()
        .navigationTitle(session.nickname.isEmpty ? "对话" : session.nickname)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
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
