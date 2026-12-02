import SwiftUI

/// The signed-in content account's homepage: stats, follow lists, playlists.
///
/// 私信 is deliberately a placeholder: the cloud DM routes are undocumented,
/// risk being risk-controlled, and the desktop build never shipped them. The
/// row explains that instead of pretending to be a feature.
struct OnlineProfileView: View {
    let userID: Int64

    @Environment(OnlineMusicService.self) private var online

    @State private var profile: OnlineUserProfile?
    @State private var errorMessage: String?
    /// Which follow list is open, if any. One enum instead of two booleans so
    /// the two sheets cannot both be asked for at once.
    @State private var followList: FollowList?

    private enum FollowList: String, Identifiable {
        case follows
        case followers

        var id: String { rawValue }
        var title: String { self == .follows ? "关注" : "粉丝" }
        var isFollows: Bool { self == .follows }
    }

    var body: some View {
        List {
            headerSection
            actionSection
            playlistsSection
        }
        .navigationTitle("个人主页")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $followList) { list in
            NavigationStack {
                OnlineFollowListView(userID: userID, isFollows: list.isFollows)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { followList = nil }
                        }
                    }
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: Sp.m) {
                if let urlString = profile?.avatarURL ?? online.contentAccount?.avatarURLString,
                   let url = URL(string: urlString)?.upgradedToHTTPS {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Circle().fill(.quaternary)
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(Circle())
                } else {
                    Image(systemName: "person.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: Sp.xs) {
                    Text(profile?.nickname ?? online.contentAccount?.displayName ?? "未登录")
                        .font(.title3.weight(.bold))
                    if let signature = profile?.signature, !signature.isEmpty {
                        Text(signature)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
            }
            .padding(.vertical, Sp.xs)

            if let profile {
                HStack {
                    stat("等级", "\(profile.level ?? 0)")
                    stat("听歌", "\(profile.listenSongs ?? 0)")
                    Button { followList = .follows } label: { stat("关注", "\(profile.followsCount ?? 0)") }
                        .buttonStyle(.plain)
                    Button { followList = .followers } label: { stat("粉丝", "\(profile.followersCount ?? 0)") }
                        .buttonStyle(.plain)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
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
    }

    private var actionSection: some View {
        Section("更多") {
            // Placeholder, as agreed: the DM routes are undocumented and carry
            // risk-control exposure. The row says so honestly.
            Label("私信（暂未开放）", systemImage: "bubble.right")
                .foregroundStyle(.secondary)
        }
    }

    private var playlistsSection: some View {
        Section("歌单") {
            let playlists = online.myPlaylists
            if playlists.isEmpty {
                Text(online.isLoadingHome ? "加载中…" : "暂无歌单")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                ForEach(playlists) { playlist in
                    HStack(spacing: Sp.s) {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(.secondary)
                        Text(playlist.name)
                            .lineLimit(1)
                        Spacer()
                        Text("\(playlist.trackCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func load() async {
        errorMessage = nil
        do {
            profile = try await online.currentUserDetail()
            if online.myPlaylists.isEmpty {
                await online.loadHome()
            }
        } catch {
            errorMessage = "主页信息加载失败：\(error.localizedDescription)"
        }
    }
}

/// Follow / fan list, pushed from the profile's stats row.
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
            }
            ForEach(users) { user in
                HStack(spacing: Sp.s) {
                    if let urlString = user.avatarURL, let url = URL(string: urlString)?.upgradedToHTTPS {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Circle().fill(.quaternary)
                        }
                        .frame(width: 40, height: 40)
                        .clipShape(Circle())
                    } else {
                        Image(systemName: "person.circle.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(.secondary)
                    }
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
            if hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .task { await loadMore() }
            }
        }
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
