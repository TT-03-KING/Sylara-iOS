import SwiftUI
import UIKit

/// Full-page song comments: hot/latest, like, post, reply, author profiles.
///
/// Presented as a full-screen cover from the player (not a half sheet), so the
/// page has its own navigation stack and a close button instead of a "完成"
/// button that never explained what it completed.
struct SongCommentsView: View {
    /// Provider track id. Passed in rather than derived from a `Song`: the
    /// player may be playing a local copy of an online song, and that copy has
    /// no id of its own.
    let trackID: String

    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online
    @Environment(AppSettings.self) private var settings

    @State private var sort: OnlineCommentSort = .hot
    @State private var comments: [OnlineComment] = []
    @State private var total: Int?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var hasMore = false
    @State private var nextBeforeTime: Double = 0
    @State private var draft = ""
    @State private var replyTarget: OnlineComment?
    @State private var isSending = false
    @State private var actionError: String?
    @FocusState private var composerFocused: Bool

    private var navTitle: String {
        guard let total else { return "评论" }
        return "评论 \(total)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sortPicker
                commentList
                composer
            }
            .background { PageBackgroundLayer() }
            .pageNavigationBar()
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .accessibilityLabel("关闭")
                }
                // 多行输入框的回车是换行，键盘没有自带「完成」；不给一个收起的
                // 入口，输入法只能靠下滑关掉。
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        composerFocused = false
                    }
                }
            }
            .task { await reload() }
            .alert("操作失败", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("好", role: .cancel) { actionError = nil }
            } message: {
                Text(actionError ?? "")
            }
        }
    }

    private var sortPicker: some View {
        Picker("排序", selection: Binding(
            get: { sort },
            set: { newValue in
                sort = newValue
                Task { await reload() }
            }
        )) {
            ForEach(OnlineCommentSort.allCases) { value in
                Text(value.title).tag(value)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, Sp.playerGutter)
        .padding(.vertical, Sp.s)
    }

    private var commentList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Sp.m) {
                if comments.isEmpty {
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else if let errorMessage {
                        VStack(spacing: Sp.s) {
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("重新加载") { Task { await reload() } }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                    } else {
                        Text("还没有评论")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                } else {
                    ForEach(comments) { comment in
                        commentRow(comment)
                        if hasMore, comment.id == comments.last?.id {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .task { await loadMore() }
                        }
                    }
                }
            }
            .padding(.horizontal, Sp.playerGutter)
            .padding(.bottom, Sp.l)
            // 点列表空白处收起输入法。输入框在底部，键盘一升起就盖住了列表，
            // 手机上没有别的「点外面」可用。
            .contentShape(Rectangle())
            .onTapGesture {
                composerFocused = false
            }
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        // 评论少的时候列表下方全是空白，那一片也要能收键盘。
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { composerFocused = false }
        }
    }

    private func commentRow(_ comment: OnlineComment) -> some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            HStack(spacing: Sp.s) {
                // Tapping the author opens their profile. A navigation link
                // inside the comments page's own stack keeps "back" going to
                // the comment list, not out of the page.
                NavigationLink {
                    OnlineProfileView(userID: Int64(comment.userID), isSelf: false)
                } label: {
                    HStack(spacing: Sp.s) {
                        RemoteAvatar(urlString: comment.avatarURL, side: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(comment.nickname)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(comment.dateText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    toggleLike(comment)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: comment.liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                        Text("\(comment.likedCount)")
                    }
                    .font(.caption)
                    .foregroundStyle(comment.liked ? settings.tintColor : Color.secondary)
                }
                .buttonStyle(.plain)
            }

            Text(comment.content)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                // 长按只给「复制」。系统自带的文本选择菜单会多出一个分享项，
                // 分享一条别人的评论没有意义，而且菜单语言跟着系统走。
                .contextMenu {
                    Button {
                        copy(comment.content)
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                }

            ForEach(Array(comment.replies.enumerated()), id: \.offset) { _, reply in
                Text("\(reply.nickname)：\(reply.content)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Sp.s)
                    .padding(.vertical, Sp.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: Rd.card))
                    .contextMenu {
                        Button {
                            copy(reply.content)
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                        }
                    }
            }

            HStack {
                Button("回复") {
                    replyTarget = comment
                    composerFocused = true
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.vertical, Sp.xs)
    }

    private var composer: some View {
        VStack(spacing: Sp.xs) {
            if let target = replyTarget {
                HStack {
                    Text("回复 \(target.nickname)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: Sp.s) {
                TextField("说点什么…", text: $draft, axis: .vertical)
                    .font(.subheadline)
                    .lineLimit(1...4)
                    .focused($composerFocused)

                Button {
                    Task { await send() }
                } label: {
                    if isSending {
                        ProgressView()
                    } else {
                        Image(systemName: "paperplane.fill")
                    }
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
                .opacity(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
            .padding(.horizontal, Sp.m)
            .padding(.vertical, Sp.s)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
        }
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, Sp.xs)
        .padding(.bottom, Sp.m)
    }

    // MARK: - 数据

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func reload() async {
        isLoading = true
        errorMessage = nil
        do {
            let page = try await online.comments(trackID: trackID, sort: sort)
            comments = page.items(for: sort)
            total = page.total
            hasMore = page.hasMore
            nextBeforeTime = comments.last?.time ?? 0
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard hasMore, !isLoading else { return }
        do {
            let page = try await online.comments(trackID: trackID, sort: sort, offset: comments.count, beforeTime: nextBeforeTime)
            let rows = page.items(for: sort).filter { row in !comments.contains(where: { $0.id == row.id }) }
            comments += rows
            hasMore = page.hasMore && !rows.isEmpty
            nextBeforeTime = comments.last?.time ?? nextBeforeTime
        } catch {
            // Paging failing silently is fine; the list keeps what it had.
        }
    }

    /// Flips the like optimistically, count included: the number must move on
    /// the same frame as the tint, otherwise the button reads as "selected but
    /// did not register". A server rejection rolls both back.
    private func toggleLike(_ comment: OnlineComment) {
        guard let index = comments.firstIndex(where: { $0.id == comment.id }) else { return }
        let liking = !comments[index].liked
        comments[index].liked = liking
        comments[index].likedCount = max(0, comments[index].likedCount + (liking ? 1 : -1))
        Task {
            do {
                try await online.likeComment(liking, trackID: trackID, commentID: comment.id)
            } catch {
                if let rollback = comments.firstIndex(where: { $0.id == comment.id }) {
                    comments[rollback].liked = !liking
                    comments[rollback].likedCount = max(0, comments[rollback].likedCount + (liking ? -1 : 1))
                }
                actionError = error.localizedDescription
            }
        }
    }

    private func send() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        isSending = true
        defer { isSending = false }
        do {
            try await online.sendComment(content, trackID: trackID, replyingTo: replyTarget?.id)
            draft = ""
            replyTarget = nil
            await reload()
        } catch {
            actionError = error.localizedDescription
        }
    }
}
