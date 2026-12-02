import SwiftUI

/// Song comments for an online track: hot/latest list, like, post, reply.
///
/// Read-only for offline use — the routes key on the provider id, which local
/// songs do not have, and the sheet is only offered for online songs anyway.
struct SongCommentsView: View {
    let song: Song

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
    @State private var likedIDs: Set<Int> = []
    @FocusState private var composerFocused: Bool

    private var textColor: Color { settings.playerTextColor }

    /// A plain `guard let` rather than `total.map { ... } ?? "评论"`: in a
    /// SwiftUI file the optional's `map` also matches the `Optional: Gesture`
    /// overload, which fails to compile with a baffling error.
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
            .background(.ultraThinMaterial)
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await reload()
            }
            .alert("操作失败", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("好", role: .cancel) { actionError = nil }
            } message: {
                Text(actionError ?? "")
            }
            .preferredColorScheme(.dark)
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
                            .tint(textColor)
                            .frame(maxWidth: .infinity, minHeight: 140)
                    } else if let errorMessage {
                        VStack(spacing: Sp.s) {
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(textColor.opacity(0.7))
                            Button("重新加载") { Task { await reload() } }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity, minHeight: 140)
                    } else {
                        Text("还没有评论")
                            .font(.subheadline)
                            .foregroundStyle(textColor.opacity(0.6))
                            .frame(maxWidth: .infinity, minHeight: 140)
                    }
                } else {
                    ForEach(comments) { comment in
                        commentRow(comment)
                        if hasMore, comment.id == comments.last?.id {
                            ProgressView()
                                .tint(textColor)
                                .frame(maxWidth: .infinity)
                                .task { await loadMore() }
                        }
                    }
                }
            }
            .padding(.horizontal, Sp.playerGutter)
            .padding(.bottom, Sp.l)
        }
        .scrollIndicators(.hidden)
    }

    private func commentRow(_ comment: OnlineComment) -> some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            HStack(spacing: Sp.s) {
                AsyncImage(url: comment.avatarURL.flatMap { URL(string: $0)?.upgradedToHTTPS }) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Circle().fill(textColor.opacity(0.12))
                }
                .frame(width: 32, height: 32)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(comment.nickname)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(textColor.opacity(0.85))
                        .lineLimit(1)
                    Text(comment.date.formatted(.dateTime.year().month().day()))
                        .font(.caption2)
                        .foregroundStyle(textColor.opacity(0.5))
                }

                Spacer()

                // Like toggle. The local flag flips at once; the server answer
                // only updates the count when it comes back.
                Button {
                    toggleLike(comment)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: likedIDs.contains(comment.id) ? "hand.thumbsup.fill" : "hand.thumbsup")
                        Text("\(comment.likedCount)")
                    }
                    .font(.caption)
                    .foregroundStyle(likedIDs.contains(comment.id) ? settings.tintColor : textColor.opacity(0.55))
                }
                .buttonStyle(.plain)
            }

            Text(comment.content)
                .font(.subheadline)
                .foregroundStyle(textColor.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)

            ForEach(Array(comment.replies.enumerated()), id: \.offset) { _, reply in
                Text("\(reply.nickname)：\(reply.content)")
                    .font(.caption)
                    .foregroundStyle(textColor.opacity(0.6))
                    .padding(.horizontal, Sp.s)
                    .padding(.vertical, Sp.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(textColor.opacity(0.06), in: RoundedRectangle(cornerRadius: Rd.card))
            }

            HStack {
                Button("回复") { replyTarget = comment; composerFocused = true }
                    .font(.caption)
                    .foregroundStyle(textColor.opacity(0.55))
                Spacer()
            }
        }
        .padding(.vertical, Sp.xs)
    }

    private var composer: some View {
        VStack(spacing: Sp.xs) {
            if let target = replyTarget {
                // The shadow (`target`) is for display only; the clear button
                // assigns the real @State, so it must not be named the same.
                HStack {
                    Text("回复 \(target.nickname)")
                        .font(.caption)
                        .foregroundStyle(textColor.opacity(0.6))
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(textColor.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: Sp.s) {
                TextField("说点什么…", text: $draft, axis: .vertical)
                    .font(.subheadline)
                    .lineLimit(1...4)
                    .focused($composerFocused)
                    .foregroundStyle(textColor)

                Button {
                    Task { await send() }
                } label: {
                    if isSending {
                        ProgressView().tint(textColor)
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
            .background(textColor.opacity(0.08), in: RoundedRectangle(cornerRadius: Rd.card, style: .continuous))
        }
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, Sp.xs)
        .padding(.bottom, Sp.m)
    }

    // MARK: - 数据

    private func reload() async {
        isLoading = true
        errorMessage = nil
        do {
            let page = try await online.comments(for: song, sort: sort)
            comments = page.items(for: sort)
            total = page.total
            hasMore = page.hasMore
            nextBeforeTime = comments.last?.time ?? 0
            likedIDs = Set(comments.filter(\.liked).map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func loadMore() async {
        guard hasMore, !isLoading else { return }
        do {
            let page = try await online.comments(for: song, sort: sort, offset: comments.count, beforeTime: nextBeforeTime)
            let rows = page.items(for: sort).filter { row in !comments.contains(where: { $0.id == row.id }) }
            comments += rows
            hasMore = page.hasMore && !rows.isEmpty
            nextBeforeTime = comments.last?.time ?? nextBeforeTime
        } catch {
            // Paging failing silently is fine; the list keeps what it had.
        }
    }

    private func toggleLike(_ comment: OnlineComment) {
        let liking = !likedIDs.contains(comment.id)
        if liking {
            likedIDs.insert(comment.id)
        } else {
            likedIDs.remove(comment.id)
        }
        Task {
            do {
                try await online.likeComment(liking, song: song, commentID: comment.id)
            } catch {
                // Undo the optimistic flip and explain.
                if liking {
                    likedIDs.remove(comment.id)
                } else {
                    likedIDs.insert(comment.id)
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
            try await online.sendComment(content, song: song, replyingTo: replyTarget?.id)
            draft = ""
            replyTarget = nil
            await reload()
        } catch {
            actionError = error.localizedDescription
        }
    }
}
