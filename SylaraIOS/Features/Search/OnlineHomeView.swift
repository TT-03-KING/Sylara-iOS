import SwiftUI
import UIKit

/// The 在线 tab when nothing is being searched for.
///
/// Laid out as shelves of three-column cards, matching the desktop app: this
/// screen is a browse surface, and the individual tracks live one level down.
struct OnlineHomeView: View {
    @Environment(OnlineMusicService.self) private var online
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library

    @State private var showsLogin = false
    @State private var showsCreatePlaylist = false
    @State private var newPlaylistName = ""
    /// One playlist update at a time: a second long-press during the fetch
    /// would refill the same slot twice or overwrite the first result.
    @State private var isUpdatingPlaylists = false
    /// 推荐歌单区右上角刷新按钮进行中
    @State private var isRefreshingHome = false

    private let columns = Array(
        repeating: GridItem(.flexible(), spacing: Sp.m),
        count: 3
    )

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Sp.xl) {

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

                if !online.banners.isEmpty {
                    OnlineBannerCarousel(banners: online.banners)
                }

                if !online.recommendedPlaylists.isEmpty || !online.dailyTracks.isEmpty {
                    recommendedSection
                }

                if !online.newAlbums.isEmpty {
                    newAlbumsSection
                }

                categoriesSection

                if !online.toplists.isEmpty {
                    toplistsSection
                }

                if !online.topArtists.isEmpty {
                    topArtistsSection
                }

                if !online.hotPlaylists.isEmpty {
                    hotPlaylistsSection
                }

                // Shown whenever there is an account, even with nothing in it:
                // that is where the create button lives, and hiding the section
                // on an empty account left no way to make the first playlist.
                if online.session.isLoggedIn
                    || !online.myPlaylists.isEmpty
                    || !online.recentTracks.isEmpty {
                    myPlaylistsSection
                }
            }
            .padding(.top, Sp.xs)
            .padding(.bottom, Sp.xxl)
        }
        .scrollIndicators(.hidden)
        .task {
            // Re-appearances of this tab get a light account refresh (nickname,
            // VIP badge) before the cached home short-circuits the full load.
            await online.refreshAccountIfLoaded()
            await online.loadHome()
        }
        .sheet(isPresented: $showsLogin) {
            OnlineLoginSheet()
        }
        .alert("新建歌单", isPresented: $showsCreatePlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("取消", role: .cancel) { newPlaylistName = "" }
            Button("创建") { createPlaylist() }
        } message: {
            Text("歌单会建在你的网易云账号里，可以在 App 里继续添加歌曲。")
        }
    }


    private func createPlaylist() {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        newPlaylistName = ""
        Task { @MainActor in
            do {
                let created = try await online.createPlaylist(named: name)
                library.notify("已新建《\(created.displayName)》")
            } catch {
                // Reported through the store's own alert: two `.alert`
                // modifiers on one view is a known way to lose one of them.
                library.errorPresentation = AppErrorPresentation(
                    title: "新建歌单失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    /// 收藏一个推荐歌单（长按菜单里的"收藏歌单"）。
    ///
    /// The service does the three steps — subscribe, refill the slot, reload
    /// 我的歌单 — and this view only gives the touches their feedback. A card
    /// fades out and its replacement fades in through the transitions on the
    /// grids.
    private func subscribe(_ playlist: NeteasePlaylist) {
        guard !isUpdatingPlaylists else { return }
        isUpdatingPlaylists = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { @MainActor in
            defer { isUpdatingPlaylists = false }
            do {
                try await online.subscribeRecommendedPlaylist(playlist)
                library.notify("已收藏歌单《\(playlist.displayName)》")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "收藏歌单失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    /// 取消收藏（长按"我的歌单"里的收藏卡）。卡片通过网格自身的透明度过渡
    /// 原地淡出，其余卡片平滑补位。
    private func unsubscribe(_ playlist: NeteasePlaylist) {
        guard !isUpdatingPlaylists else { return }
        isUpdatingPlaylists = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task { @MainActor in
            defer { isUpdatingPlaylists = false }
            do {
                try await online.unsubscribePlaylist(playlist)
                library.notify("已取消收藏《\(playlist.displayName)》")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "取消收藏失败",
                    message: error.localizedDescription
                )
            }
        }
    }

    // MARK: - 问候语

    /// Five buckets, with the boundaries the design calls for.
    ///
    /// Rendered by `SearchView` in the navigation bar, not in this scroll view:
    /// that is what keeps this tab's top level with the other four.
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
            // 标题右侧是刷新按钮：刷新推荐歌单与我的歌单（含我喜欢/最近播放）。
            // 下拉刷新已移除，这是唯一的主动刷新入口。
            //
            // 用 .center 而不是 .firstTextBaseline：刷新时按钮内容在"图标"和
            // "转圈"之间切换，两者的基线不同，基线对齐会把标题拽得跳一下。
            HStack(alignment: .center) {
                Text("推荐歌单")
                    .font(Ty.sectionTitle)
                Spacer(minLength: Sp.s)
                Button {
                    guard !isRefreshingHome else { return }
                    isRefreshingHome = true
                    Task { @MainActor in
                        defer { isRefreshingHome = false }
                        await online.loadHome(force: true)
                    }
                } label: {
                    Group {
                        if isRefreshingHome {
                            ProgressView()
                                // 转圈也是黑（浅色模式）/白（深色模式），不用主题色
                                .tint(Color.primary)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                // 黑（浅色模式）/白（深色模式）文字色，不用主题色
                                .foregroundStyle(.primary)
                        }
                    }
                    // 灰底圆形底座，点击目标也更舒服
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(Color(uiColor: .tertiarySystemFill))
                    )
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingHome)
                // 按钮整体恒定尺寸：里面图标/转圈怎么切换都不影响行高与对齐
                .frame(width: 34, height: 34)
                .contentShape(Circle())
                // 离右边缘留一点距离，不贴边
                .padding(.trailing, Sp.m)
            }
            .padding(.horizontal, Sp.gutter)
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
                // 每日推荐之后固定再取八个：加上每日推荐刚好一屏三行，再多
                // 就该去歌单页看了。
                ForEach(online.recommendedPlaylists.prefix(8)) { playlist in
                    let collected = online.myPlaylists.contains { $0.id == playlist.id }
                    NavigationLink {
                        OnlinePlaylistDetailView(playlist: playlist)
                    } label: {
                        OnlineGridCard(
                            artworkURL: playlist.coverURL,
                            title: playlist.displayName
                        )
                    }
                    .buttonStyle(.plain)
                    // 长按弹菜单：和长按歌曲的交互一致，收藏是菜单里的一项，
                    // 而不是长按直接收藏。contextMenu 原生就是长按触发，且
                    // 不影响点击进入歌单详情。
                    //
                    // 已经收藏的歌单只给"取消收藏"——同一张卡上再给一次"收藏"
                    // 既做不到，也让人以为没收藏成功。
                    .contextMenu {
                        if online.session.isLoggedIn {
                            if collected {
                                Button(role: .destructive) {
                                    unsubscribe(playlist)
                                } label: {
                                    Label("取消收藏", systemImage: "bookmark.slash")
                                }
                            } else {
                                Button {
                                    subscribe(playlist)
                                } label: {
                                    Label("收藏歌单", systemImage: "plus.square.on.square")
                                }
                            }
                        } else {
                            Button {
                                showsLogin = true
                            } label: {
                                Label("登录后可收藏", systemImage: "person.crop.circle")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Sp.gutter)
        }
    }

    // MARK: - 新碟 / 分类 / 排行榜 / 歌手 / 热门歌单

    private var newAlbumsSection: some View {
        OnlineHorizontalShelf(title: "新碟上架") {
            ForEach(online.newAlbums) { album in
                NavigationLink {
                    OnlineAlbumDetailView(album: album)
                } label: {
                    OnlineShelfCard(
                        artworkURL: album.coverURL,
                        title: album.name,
                        subtitle: album.artist
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var categoriesSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            Text("分类歌单")
                .font(Ty.sectionTitle)
                .padding(.horizontal, Sp.gutter)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Sp.s) {
                    ForEach(OnlineHomeCategories.all) { item in
                        NavigationLink {
                            OnlineCategoryView(category: item.title)
                        } label: {
                            OnlineCategoryTile(title: item.title, systemImage: item.icon)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Sp.gutter)
            }
        }
    }

    private var toplistsSection: some View {
        OnlineHorizontalShelf(title: "排行榜") {
            ForEach(online.toplists) { chart in
                NavigationLink {
                    OnlinePlaylistDetailView(
                        playlist: NeteasePlaylist(
                            id: chart.id,
                            name: chart.name,
                            coverURL: chart.coverURL,
                            trackCount: 0,
                            creatorID: 0,
                            isOwned: false
                        )
                    )
                } label: {
                    OnlineShelfCard(
                        artworkURL: chart.coverURL,
                        title: chart.name,
                        subtitle: chart.subtitle
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var topArtistsSection: some View {
        OnlineHorizontalShelf(title: "推荐歌手") {
            ForEach(online.topArtists) { artist in
                NavigationLink {
                    ArtistDetailView(artist: artist)
                } label: {
                    OnlineShelfCard(
                        artworkURL: artist.avatarURL,
                        title: artist.name,
                        subtitle: "歌手"
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var hotPlaylistsSection: some View {
        OnlineHorizontalShelf(title: "热门歌单") {
            ForEach(online.hotPlaylists) { playlist in
                NavigationLink {
                    OnlinePlaylistDetailView(playlist: playlist)
                } label: {
                    OnlineShelfCard(
                        artworkURL: playlist.coverURL,
                        title: playlist.displayName,
                        subtitle: playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 我的歌单（最近播放排在最后一个）

    private var myPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: Sp.m) {
            myPlaylistsHeader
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
                    // A freshly collected playlist lands at the newest position
                    // (after 我的喜欢 and the account's own playlists), shown
                    // plainly — no fade, no reflow animation; the user asked for
                    // the cheap path. Long-pressing a collected one offers
                    // un-collect; the account's own playlists offer nothing —
                    // they cannot be un-collected on the server.
                    .contextMenu {
                        if !playlist.isOwned {
                            Button(role: .destructive) {
                                unsubscribe(playlist)
                            } label: {
                                Label("取消收藏", systemImage: "bookmark.slash")
                            }
                        }
                    }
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

    /// Section header with a create action, so an empty account is not a dead
    /// end: without it the only way to get a playlist was the website.
    private var myPlaylistsHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("我的歌单")
                .font(Ty.sectionTitle)
            Spacer(minLength: Sp.s)
            if online.session.isLoggedIn {
                Button {
                    newPlaylistName = ""
                    showsCreatePlaylist = true
                } label: {
                    Label("新建", systemImage: "plus.circle")
                        .labelStyle(.titleAndIcon)
                        .font(Ty.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
            Text("\(online.myPlaylists.count) 个")
                .font(Ty.caption)
                .foregroundStyle(.secondary)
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

/// The membership marker next to the account name: gold only for an active
/// membership, muted grey for an ordinary account.
struct VipBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    let level: NeteaseVipLevel

    var body: some View {
        Text(level.label ?? "VIP")
            .font(.system(size: 9, weight: .heavy))
            .foregroundStyle(foreground)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background {
                if level == .none {
                    Capsule().fill(
                        colorScheme == .dark
                            ? Color.white.opacity(0.16)
                            : Color.black.opacity(0.10)
                    )
                } else {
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
                }
            }
            .accessibilityLabel(level == .none ? "非会员" : (level.label ?? "会员"))
    }

    private var foreground: Color {
        level == .none
            ? .secondary
            : Color(red: 0.32, green: 0.20, blue: 0.02)
    }
}
