import SwiftUI

/// A user's homepage: profile stats, follow lists and playlists.
///
/// Works for the signed-in content account (`isSelf`) and for anyone else —
/// comment authors and follow-list rows push this same screen with their own
/// id. Everything is pushed onto the enclosing navigation stack, so "back"
/// always returns to the previous screen rather than jumping out to a tab.
struct OnlineProfileView: View {
    let userID: Int64
    var isSelf: Bool = true

    @Environment(OnlineMusicService.self) private var online

    @State private var profile: OnlineUserProfile?
    @State private var playlists: [NeteasePlaylist] = []
    @State private var errorMessage: String?
    @State private var isLoading = false
    @State private var isFollowed = false
    @State private var isFollowToggling = false
    /// 关注 / 粉丝列表的跳转目标。一行里放两个 NavigationLink 会互相干扰，
    /// 所以换成显式目标 + `navigationDestination(item:)`。
    @State private var activeFollowList: FollowListKind?

    private enum FollowListKind: Hashable {
        case follows
        case followers
    }

    var body: some View {
        List {
            headerSection
            // 互动 belongs to the signed-in account only: another user's page
            // showing a "私信" door that leads to *my* inbox was nonsense.
            if isSelf {
                actionSection
            } else {
                // 别人的主页：直接开一个与 TA 的会话（可发送）。
                Section("互动") {
                    NavigationLink {
                        OnlineConversationView(
                            session: OnlineDMSession(
                                userID: userID,
                                nickname: displayName,
                                avatarURL: avatarString,
                                lastMessage: "",
                                updatedAt: 0,
                                unreadCount: 0
                            )
                        )
                    } label: {
                        Label("私信", systemImage: "bubble.right")
                    }
                    .listRowBackground(Color.clear)
                }
            }
            playlistsSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background { PageBackgroundLayer() }
        .pageNavigationBar()
        .navigationTitle(isSelf ? "个人主页" : displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Show whatever is already known immediately; the network refresh
            // only fills in the numbers, so entering the page never flashes a
            // blank header or a loading state.
            seedFromCache()
            await load()
        }
        // 下拉刷新明确绕过缓存：用户主动拉动就是要新数字。
        .refreshable {
            await load(forceRefresh: true)
        }
        // 注册在 List 层而不是那一行里：List 的行是懒加载的，destination 挂在
        // 行内容上可能注册不上（点了没反应）。
        .navigationDestination(item: $activeFollowList) { destination in
            OnlineFollowListView(userID: userID, isFollows: destination == .follows)
        }
    }

    // MARK: - 头部

    /// The name and avatar already stored on the session — available before
    /// the detail request answers.
    private var cachedAccount: OnlineAccount? {
        isSelf ? online.contentAccount : nil
    }

    private var displayName: String {
        profile?.nickname ?? cachedAccount?.displayName ?? "用户"
    }

    private var avatarString: String? {
        profile?.avatarURL ?? cachedAccount?.avatarURLString
    }

    private var vipLevel: NeteaseVipLevel? {
        isSelf ? cachedAccount?.vipLevel : nil
    }

    private var signatureText: String {
        if let signature = profile?.signature, !signature.isEmpty { return signature }
        return isSelf ? "暂无个性标签" : "这个人很懒，什么都没写"
    }

    private func seedFromCache() {
        guard isSelf, profile == nil, let account = online.contentAccount else { return }
        profile = OnlineUserProfile(
            userID: account.userID,
            nickname: account.nickname,
            avatarURL: account.avatarURLString,
            signature: nil,
            level: nil,
            listenSongs: nil,
            followsCount: nil,
            followersCount: nil,
            playlistCount: nil
        )
        playlists = online.myPlaylists
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: Sp.m) {
                RemoteAvatar(urlString: avatarString, side: 64)

                VStack(alignment: .leading, spacing: Sp.xs) {
                    HStack(spacing: Sp.s) {
                        Text(displayName)
                            .font(.title3.weight(.bold))
                            .lineLimit(1)
                        if let vipLevel, vipLevel != .none {
                            VipBadge(level: vipLevel)
                        }
                    }
                    Text(signatureText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()

                if !isSelf {
                    Button {
                        Task { await toggleFollow() }
                    } label: {
                        Text(isFollowed ? "已关注" : "关注")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, Sp.m)
                            .padding(.vertical, Sp.xs + 2)
                            .background(
                                isFollowed ? Color.primary.opacity(0.10) : Color.accentColor,
                                in: Capsule()
                            )
                            .foregroundStyle(isFollowed ? Color.secondary : Color.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(isFollowToggling)
                }
            }
            .padding(.vertical, Sp.xs)

            HStack {
                stat("等级", "\(profile?.level ?? 0)")
                stat("听歌", "\(profile?.listenSongs ?? 0)")

                // 关注 / 粉丝是显式的两颗按钮 + 一个 navigationDestination(item:)。
                // 之前是两颗 NavigationLink 挤在同一行里：List 的一行只会整行响应，
                // 点谁都会激活其中一个（通常是最后一个），后退栈里还多出一层——
                // "点听歌也进粉丝，返回却是关注"就是这么来的。
                Button {
                    activeFollowList = .follows
                } label: {
                    stat("关注", "\(profile?.followsCount ?? 0)")
                }
                .buttonStyle(.plain)

                Button {
                    activeFollowList = .followers
                } label: {
                    stat("粉丝", "\(profile?.followersCount ?? 0)")
                }
                .buttonStyle(.plain)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Color.clear)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.subheadline.weight(.semibold))
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    /// 互动: the things that connect to other people. 私信 opens a read-only
    /// message list; sending is explained there rather than offered and broken.
    private var actionSection: some View {
        Section("互动") {
            NavigationLink {
                OnlineMessagesView()
            } label: {
                Label("私信", systemImage: "bubble.right")
            }
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - 歌单

    private var playlistsSection: some View {
        Section("歌单") {
            if playlists.isEmpty {
                Text(isLoading ? "加载中…" : "暂无歌单")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                ForEach(playlists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        HStack(spacing: Sp.s) {
                            RemoteAvatar(
                                urlString: playlist.coverURL?.absoluteString,
                                side: 44,
                                cornerRadius: 9
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.displayName)
                                    .lineLimit(1)
                                Text("\(playlist.trackCount) 首\(playlist.isOwned ? " · 自建" : "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    // The server lists a user's own and collected playlists in
                    // one array without saying which is which; `subscribed`
                    // does say it, so only the action that can actually work is
                    // offered. An already-collected playlist used to show both
                    // "收藏歌单" and "取消收藏".
                    .contextMenu {
                        if !playlist.isOwned {
                            if playlist.isSubscribed == true {
                                Button {
                                    Task { await subscribe(playlist, subscribe: false) }
                                } label: {
                                    Label("取消收藏", systemImage: "heart.slash")
                                }
                            } else {
                                Button {
                                    Task { await subscribe(playlist, subscribe: true) }
                                } label: {
                                    Label("收藏歌单", systemImage: "heart")
                                }
                            }
                        }
                    }
                }
            }
        }
        .listRowBackground(Color.clear)
    }

    private func load(forceRefresh: Bool = false) async {
        isLoading = true
        errorMessage = nil
        // 数字来自服务层的短期缓存：切 Tab 回来直接命中，不会每次都重发
        // userDetail 的三级请求（失败时要发三次，切回来一圈明显卡顿）。
        do {
            // Two plain branches instead of a ternary over two `try await`
            // calls: that shape has to resolve both throwing async expressions
            // at once and is exactly what makes the checker give up.
            let detail: OnlineUserProfile
            if forceRefresh {
                detail = try await online.userDetail(userID: userID)
            } else {
                detail = try await online.cachedUserDetail(userID: userID)
            }
            profile = detail
            isFollowed = detail.followed ?? isFollowed
            if isSelf {
                playlists = online.myPlaylists
                if playlists.isEmpty {
                    playlists = (try? await online.playlists(userID: userID)) ?? []
                }
            } else {
                playlists = (try? await online.playlists(userID: userID)) ?? []
            }
        } catch {
            errorMessage = "主页信息加载失败：\(error.localizedDescription)"
        }
        isLoading = false
    }

    /// 收藏 / 取消收藏一个歌单。Both outcomes are reported through the library's
    /// toast, because this menu has no row of its own to put a message in.
    private func subscribe(_ playlist: NeteasePlaylist, subscribe: Bool) async {
        do {
            if subscribe {
                try await online.subscribeRecommendedPlaylist(playlist)
            } else {
                try await online.unsubscribePlaylist(playlist)
            }
            // The menu is built from `playlist.isSubscribed`, so the row's own
            // state has to move too — otherwise it keeps offering the action
            // that was just performed.
            if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
                playlists[index].isSubscribed = subscribe
            }
        } catch {
            errorMessage = "\(subscribe ? "收藏" : "取消收藏")失败：\(error.localizedDescription)"
        }
    }

    /// 关注/取关 with an optimistic flip; a rejected request rolls back and
    /// says why, since the route is the fragile part of this feature.
    private func toggleFollow() async {
        guard !isSelf, !isFollowToggling else { return }
        let target = !isFollowed
        isFollowToggling = true
        isFollowed = target
        do {
            try await online.followUser(target, userID: userID)
        } catch {
            isFollowed = !target
            errorMessage = "\(target ? "关注" : "取消关注")失败：\(error.localizedDescription)"
        }
        isFollowToggling = false
    }
}

/// Follow / fan list. Pushed (not presented), so back returns to the profile.
struct OnlineFollowListView: View {
    let userID: Int64
    /// `true` for the accounts this user follows, `false` for the fans.
    let isFollows: Bool

    @Environment(OnlineMusicService.self) private var online

    @State private var users: [OnlineUserSummary] = []
    @State private var errorMessage: String?
    @State private var isLoading = true
    @State private var hasMore = false

    var body: some View {
        List {
            if users.isEmpty && !isLoading {
                Text(errorMessage ?? "暂无记录")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
                    .listRowBackground(Color.clear)
            }
            ForEach(users) { user in
                NavigationLink {
                    OnlineProfileView(userID: user.userID, isSelf: false)
                } label: {
                    HStack(spacing: Sp.s) {
                        RemoteAvatar(urlString: user.avatarURL, side: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(user.nickname.isEmpty ? "网易云用户" : user.nickname)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            if let signature = user.signature, !signature.isEmpty {
                                Text(signature)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                    }
                }
                .listRowBackground(Color.clear)
            }
            if hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .task { await loadMore() }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background { PageBackgroundLayer() }
        .pageNavigationBar()
        .navigationTitle(isFollows ? "关注" : "粉丝")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadMore() }
    }

    private func loadMore() async {
        guard isLoading || hasMore else { return }
        isLoading = false
        errorMessage = nil
        do {
            let rows = isFollows
                ? try await online.follows(userID: userID, offset: users.count)
                : try await online.followers(userID: userID, offset: users.count)
            users += rows.filter { row in !users.contains(where: { $0.id == row.id }) }
            hasMore = rows.count >= 30
        } catch {
            errorMessage = "加载失败：\(error.localizedDescription)"
        }
    }
}
