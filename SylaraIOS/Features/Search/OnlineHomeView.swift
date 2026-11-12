import SwiftUI

/// The 在线 tab when nothing is being searched for.
///
/// Laid out as shelves of three-column cards, matching the desktop app: this
/// screen is a browse surface, and the individual tracks live one level down.
struct OnlineHomeView<SearchField: View>: View {
    /// Supplied by `SearchView` so the field sits between the greeting and the
    /// shelves — the system search bar could only live in the navigation bar,
    /// which is what pushed everything down by a whole bar's height.
    @ViewBuilder var searchField: () -> SearchField

    @Environment(OnlineMusicService.self) private var online
    @Environment(AppSettings.self) private var settings

    @State private var showsLogin = false

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: Sp.m),
        count: 3
    )

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Sp.xl) {
                greeting
                searchField()

                if !online.session.isLoggedIn {
                    loginCard
                } else if online.isLoadingHome,
                          online.dailyTracks.isEmpty,
                          online.myPlaylists.isEmpty {
                    // Only a cold shelf gets the spinner. A refresh on top of
                    // data the user is already looking at should stay invisible.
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

                if !online.recommendedPlaylists.isEmpty || !online.dailyTracks.isEmpty {
                    recommendedSection
                }

                if !online.myPlaylists.isEmpty || !online.recentTracks.isEmpty {
                    myPlaylistsSection
                }
            }
            // Tight on top so the greeting lines up with the first row of the
            // other tabs instead of floating lower than all of them.
            .padding(.top, Sp.xs)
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

    /// Headline and its tail on one row.
    ///
    /// They used to stack, which pushed the greeting to two lines and made the
    /// top of the page feel off-centre. The head is the fixed part ("中午好"),
    /// the tail is either a daily phrase or the fixed ending of that bucket.
    private var greeting: some View {
        let copy = Self.greeting(for: Date())
        // One Text, not two: two `Text` views needed two fonts, and the halves
        // read as one sentence at different sizes. Concatenating the string and
        // shrinking to fit keeps them identical in size on one line.
        let sentence = copy.headline + (copy.subtitle.map { " " + $0 } ?? "")

        return VStack(spacing: Sp.xs) {
            Text(sentence)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)

            if online.session.isLoggedIn {
                HStack(spacing: Sp.xs) {
                    Text(online.account?.displayName ?? "网易云用户")
                        .font(Ty.caption)
                        .foregroundStyle(.tertiary)
                    if let level = online.account?.vipLevel, level != .none {
                        VipBadge(level: level)
                    }
                }
            }
        }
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

    static func dailyPhrase(for date: Date) -> String {
        let day = Calendar.current.ordinality(of: .day, in: .year, for: date) ?? 1
        return OnlineGreetingPhrases.daily[day % OnlineGreetingPhrases.daily.count]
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
                // Translucent once a page background is on, so the card follows
                // it instead of reading as a white block on top.
                .fill(
                    settings.pageBackgroundStyle == .system
                        ? AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground))
                        : AnyShapeStyle(.ultraThinMaterial)
                )
        )
        .padding(.horizontal, Sp.gutter)
    }

    // MARK: - 推荐歌单（每日推荐排在第一个）

    private var recommendedSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("推荐歌单", detail: nil)
            LazyVGrid(columns: columns, spacing: Sp.l) {
                if !online.dailyTracks.isEmpty {
                    NavigationLink {
                        OnlineDailyView()
                    } label: {
                        OnlineGridCard(
                            artworkURL: online.dailyTracks.first?.artworkURL,
                            title: "每日推荐"
                        )
                    }
                    .buttonStyle(.plain)
                }
                ForEach(online.recommendedPlaylists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        OnlineGridCard(
                            artworkURL: playlist.coverURL,
                            title: playlist.displayName
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }

    // MARK: - 我的歌单（最近播放排在最后一个）

    private var myPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            sectionHeader("我的歌单", detail: "\(online.myPlaylists.count) 个")
            LazyVGrid(columns: columns, spacing: Sp.l) {
                ForEach(online.myPlaylists) { playlist in
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        OnlineGridCard(
                            artworkURL: playlist.coverURL,
                            title: playlist.displayName
                        )
                    }
                    .buttonStyle(.plain)
                }
                if !online.recentTracks.isEmpty {
                    NavigationLink {
                        OnlineRecentView()
                    } label: {
                        OnlineGridCard(
                            artworkURL: online.recentTracks.first?.artworkURL,
                            title: "最近播放"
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
}
/// Greeting copy, kept outside the view.
///
/// `OnlineHomeView` is generic — it takes the search field from `SearchView` — and
/// a generic type cannot declare a static stored property, which is exactly what
/// this list is.
private enum OnlineGreetingPhrases {
    /// One phrase per day, stable for the whole day.
    ///
    /// Seeded by the day of the year rather than picked at random so the same
    /// sentence stays put while the tab is switched back and forth — a greeting
    /// that changes on every redraw reads as a glitch rather than a flourish.
    static let daily = [
        "今天也要听点喜欢的",
        "来点不一样的吧",
        "想把好歌都放给你听",
        "今天的耳朵归你了",
        "找到你的循环曲了吗",
        "有几首歌，值得再听一遍",
        "让音乐替你说话",
        "今天的风适合听歌"
    ]
}


/// A three-column shelf card: square cover, centred title underneath.
///
/// The title is centred because the card is read as a caption under a picture,
/// not as a list row.
struct OnlineGridCard: View {
    let artworkURL: URL?
    let title: String
    var cornerRadius: CGFloat = Rd.card

    var body: some View {
        VStack(spacing: Sp.xs) {
            RemoteArtworkFill(url: artworkURL, cornerRadius: cornerRadius, symbolSize: 22)
            Text(title)
                .font(Ty.rowSubtitle)
                .foregroundStyle(.primary)
                // Two lines are always reserved. Without that a one-line title
                // makes its cell shorter than its neighbours, and the grid
                // centres each cell vertically in its row — which is exactly why
                // the covers stopped lining up across a row.
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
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
