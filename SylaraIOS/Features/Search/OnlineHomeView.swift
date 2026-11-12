import SwiftData
import SwiftUI

/// The 在线 tab when nothing is being searched for.
///
/// Laid out as shelves of three-column cards, matching the desktop app: this
/// screen is a browse surface, and the individual tracks live one level down.
struct OnlineHomeView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(LibraryStore.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Query private var songs: [Song]

    @State private var showsLogin = false

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: Sp.m),
        count: 3
    )

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Sp.xl) {
                greeting

                if !online.session.isLoggedIn {
                    loginCard
                } else if online.isLoadingHome {
                    ProgressView("正在读取账号…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, Sp.xl)
                }

                if let error = online.homeError, online.session.isLoggedIn {
                    Text(error)
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Sp.gutter)
                }

                if !online.recentTracks.isEmpty {
                    recentSection
                }

                if online.session.isLoggedIn, !online.myPlaylists.isEmpty || !online.dailyTracks.isEmpty {
                    myPlaylistsSection
                }

                if !online.recommendedPlaylists.isEmpty {
                    recommendedSection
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

    // MARK: - 问候语

    /// Headline plus a second line that varies by day.
    ///
    /// The pair is read as one sentence ("早上好" + "今天也要听点喜欢的"), which is
    /// why the night and noon buckets supply their own fixed tail instead of a
    /// daily phrase — both are short enough to be the whole greeting.
    private var greeting: some View {
        let copy = Self.greeting(for: Date())

        return VStack(spacing: Sp.xs) {
            Text(copy.headline)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(.primary)
            if let subtitle = copy.subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if online.session.isLoggedIn {
                HStack(spacing: Sp.xs) {
                    Text(online.account?.displayName ?? "网易云用户")
                        .font(Ty.caption)
                        .foregroundStyle(.tertiary)
                    if let level = online.account?.vipLevel, level != .none {
                        VipBadge(level: level)
                    }
                }
                .padding(.top, Sp.xxs)
            }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .padding(.horizontal, Sp.gutter)
    }

    /// Five buckets, with the boundaries the design calls for.
    static func greeting(for date: Date) -> (headline: String, subtitle: String?) {
        let hour = Calendar.current.component(.hour, from: date)
        switch hour {
        case 22, 23, 0, 1, 2, 3, 4, 5:
            return ("夜深了", "早点睡吧")
        case 6..<11:
            return ("早上好", dailyPhrase(for: date))
        case 11..<14:
            return ("中午好", "今天想听点什么呢？")
        case 14..<18:
            return ("下午好", dailyPhrase(for: date))
        case 18..<22:
            return ("晚上好", dailyPhrase(for: date))
        default:
            return ("你好", nil)
        }
    }

    /// One phrase per day, stable for the whole day.
    ///
    /// Seeded by the day of the year rather than picked at random so the same
    /// sentence stays put while the tab is switched back and forth — a greeting
    /// that changes on every redraw reads as a glitch rather than a flourish.
    private static let dailyPhrases = [
        "今天也要听点喜欢的",
        "来点不一样的吧",
        "想把好歌都放给你听",
        "今天的耳朵归你了",
        "找到你的循环曲了吗",
        "有几首歌，值得再听一遍",
        "让音乐替你说话",
        "今天的风适合听歌"
    ]

    static func dailyPhrase(for date: Date) -> String {
        let day = Calendar.current.ordinality(of: .day, in: .year, for: date) ?? 1
        return dailyPhrases[day % dailyPhrases.count]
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

    // MARK: - 最近播放

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("最近播放", detail: nil)
            LazyVGrid(columns: columns, spacing: Sp.l) {
                ForEach(online.recentTracks.prefix(9)) { track in
                    Button {
                        playRecent(track)
                    } label: {
                        OnlineGridCard(
                            artworkURL: track.artworkURL,
                            title: track.title,
                            subtitle: track.displayArtist,
                            cornerRadius: Rd.card
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }

    // MARK: - 我的歌单（含每日推荐）

    private var myPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("我的歌单", detail: "\(online.myPlaylists.count) 个")
            LazyVGrid(columns: columns, spacing: Sp.l) {
                if !online.dailyTracks.isEmpty {
                    NavigationLink {
                        OnlineDailyView()
                    } label: {
                        OnlineGridCard(
                            artworkURL: online.dailyTracks.first?.artworkURL,
                            title: "每日推荐",
                            subtitle: "\(online.dailyTracks.count) 首",
                            cornerRadius: Rd.card
                        )
                    }
                    .buttonStyle(.plain)
                }
                ForEach(online.myPlaylists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        OnlineGridCard(
                            artworkURL: playlist.coverURL,
                            title: playlist.displayName,
                            subtitle: "\(playlist.trackCount) 首",
                            cornerRadius: Rd.card
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }

    // MARK: - 推荐歌单

    private var recommendedSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("推荐歌单", detail: nil)
            LazyVGrid(columns: columns, spacing: Sp.l) {
                ForEach(online.recommendedPlaylists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        OnlineGridCard(
                            artworkURL: playlist.coverURL,
                            title: playlist.displayName,
                            subtitle: "\(playlist.trackCount) 首",
                            cornerRadius: Rd.card
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }

    private func sectionHeader(_ title: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(Ty.sectionTitle)
            Spacer(minLength: Sp.s)
            if let detail {
                Text(detail)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Sp.gutter)
    }

    private func playRecent(_ track: OnlineTrack) {
        Task { @MainActor in
            let resolved = await OnlinePlayback.resolve(
                [track],
                service: online,
                library: library,
                existing: songs
            )
            guard let song = resolved.first else { return }
            player.play(song: song, in: [song], title: "最近播放")
        }
    }
}

/// A three-column shelf card: square cover, centred title underneath.
///
/// The title is centred rather than leading-aligned because the card is read as
/// a label under a picture, not as a list row.
struct OnlineGridCard: View {
    let artworkURL: URL?
    let title: String
    var subtitle: String?
    var cornerRadius: CGFloat = Rd.card

    var body: some View {
        VStack(spacing: Sp.xs) {
            RemoteArtworkFill(url: artworkURL, cornerRadius: cornerRadius, symbolSize: 22)
            Text(title)
                .font(Ty.rowSubtitle)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Ty.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
        }
        .multilineTextAlignment(.center)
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
