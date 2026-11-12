import SwiftUI

/// The 在线 tab when nothing is being searched for: account, daily
/// recommendations and the account's playlists.
///
/// Laid out as cards rather than lists, mirroring the desktop app: this screen
/// is a shelf of collections, and the individual tracks live one level down.
struct OnlineHomeView: View {
    @Environment(OnlineMusicService.self) private var online
    @State private var showsLogin = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Sp.xl) {
                header

                if !online.session.isLoggedIn {
                    loginCard
                } else if online.isLoadingHome {
                    ProgressView("正在读取账号…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, Sp.xxxl)
                } else {
                    if let error = online.homeError {
                        Text(error)
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Sp.gutter)
                    }
                    if !online.dailyTracks.isEmpty {
                        dailyCard
                    }
                    if !online.myPlaylists.isEmpty {
                        playlistsSection
                    }
                    if online.dailyTracks.isEmpty,
                       online.myPlaylists.isEmpty,
                       online.homeError == nil {
                        EmptyStateView(
                            icon: "music.note.list",
                            title: "账号里还没有内容",
                            message: "试试搜索一首歌，或者把常听的加进资料库。"
                        )
                    }
                }
            }
            .padding(.top, Sp.m)
            .padding(.bottom, Sp.xxl)
        }
        .scrollIndicators(.hidden)
        .refreshable { await online.loadHome(force: true) }
        .task { await online.loadHome() }
        .sheet(isPresented: $showsLogin) {
            OnlineLoginSheet()
        }
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            Text(Self.greeting())
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)
            if online.session.isLoggedIn {
                HStack(spacing: Sp.xs) {
                    Text(online.account?.displayName ?? "网易云用户")
                        .font(Ty.rowSubtitle)
                        .foregroundStyle(.secondary)
                    if let level = online.account?.vipLevel, level != .none {
                        VipBadge(level: level)
                    }
                }
            } else {
                Text("登录后可以看到每日推荐和你的歌单")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Sp.gutter)
    }

    /// Greeting by hour of day, the same five buckets the desktop app uses.
    private static func greeting(now: Date = Date()) -> String {
        switch Calendar.current.component(.hour, from: now) {
        case 5..<11:
            return "早上好"
        case 11..<13:
            return "中午好"
        case 13..<18:
            return "下午好"
        case 18..<23:
            return "晚上好"
        default:
            return "夜深了"
        }
    }

    // MARK: - 未登录

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            Text("登录网易云音乐")
                .font(Ty.sectionTitle)
            Text("用网页登录一次，账号只保存在本机钥匙串。")
                .font(Ty.caption)
                .foregroundStyle(.secondary)
            Button("去登录") { showsLogin = true }
                .buttonStyle(.borderedProminent)
        }
        .padding(Sp.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Rd.panel, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .padding(.horizontal, Sp.gutter)
    }

    // MARK: - 每日推荐

    private var dailyCard: some View {
        NavigationLink {
            OnlineDailyView()
        } label: {
            HStack(spacing: Sp.m) {
                RemoteArtwork(
                    url: online.dailyTracks.first?.artworkURL,
                    side: 76,
                    cornerRadius: Rd.card
                )
                VStack(alignment: .leading, spacing: Sp.xxs) {
                    Text("每日推荐")
                        .font(Ty.sectionTitle)
                        .foregroundStyle(.primary)
                    Text("\(online.dailyTracks.count) 首 · 按你的口味生成")
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Sp.s)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(Sp.m)
            .background(
                RoundedRectangle(cornerRadius: Rd.panel, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Sp.gutter)
    }

    // MARK: - 我的歌单

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            HStack(alignment: .firstTextBaseline) {
                Text("我的歌单")
                    .font(Ty.sectionTitle)
                Spacer(minLength: Sp.s)
                Text("\(online.myPlaylists.count) 个")
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, Sp.gutter)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: Sp.m),
                    GridItem(.flexible(), spacing: Sp.m)
                ],
                spacing: Sp.l
            ) {
                ForEach(online.myPlaylists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        PlaylistGridCard(playlist: playlist)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }
}

/// Two-column card used by the playlist grid.
private struct PlaylistGridCard: View {
    let playlist: NeteasePlaylist

    var body: some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            RemoteArtworkFill(url: playlist.coverURL)
            Text(playlist.displayName)
                .font(Ty.rowSubtitle)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("\(playlist.trackCount) 首")
                .font(Ty.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

/// The gold tier marker shown next to the account name.
struct VipBadge: View {
    let level: NeteaseVipLevel

    var body: some View {
        Text(level.label ?? "")
            .font(.system(size: 9, weight: .heavy))
            .foregroundStyle(Color(red: 0.32, green: 0.20, blue: 0.02))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.99, green: 0.87, blue: 0.52),
                            Color(red: 0.86, green: 0.66, blue: 0.24)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            )
            .accessibilityLabel(level.label ?? "")
    }
}
