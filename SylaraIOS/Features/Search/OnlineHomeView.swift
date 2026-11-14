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

                // Two states worth surfacing here rather than only in Settings:
                // playback is borrowing another account's membership (good), or
                // it was supposed to and cannot (actionable). The shelf itself
                // belongs to the content account either way, so the note sits
                // above it instead of inside a section.
                if online.session.isLoggedIn, let note = entitlementNote {
                    HStack(spacing: Sp.xs) {
                        Image(systemName: note.isWarning
                            ? "exclamationmark.triangle.fill"
                            : "crown.fill")
                            .foregroundStyle(note.isWarning ? Color.orange : Color.accentColor)
                        Text(note.text)
                            .font(Ty.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Sp.gutter)
                }

                if !online.recommendedPlaylists.isEmpty || !online.dailyTracks.isEmpty {
                    recommendedSection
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
        .refreshable { await online.loadHome(force: true) }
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

    // MARK: - 权益状态

    /// What the playback identity amounts to right now, in one line.
    ///
    /// `nil` when there is nothing to say — one account that is not a member
    /// behaves exactly as this app always did, and a badge explaining that would
    /// be noise on the browse screen.
    private var entitlementNote: (text: String, isWarning: Bool)? {
        guard let playback = online.session.playbackAccount,
              let content = online.session.contentAccount,
              playback.slot != content.slot else {
            return nil
        }
        if playback.isMemberEntitled {
            return (text: "播放使用 \(playback.displayName) 的会员权益", isWarning: false)
        }
        return (
            text: playback.credential == .expired
                ? "会员账号登录已失效，播放会回退到当前账号的权限"
                : "会员账号已过期，播放会回退到当前账号的权限",
            isWarning: true
        )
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
            sectionHeader("推荐歌单", detail: "长按可收藏")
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
                    .contextMenu {
                        if online.session.isLoggedIn {
                            Button {
                                subscribe(playlist)
                            } label: {
                                Label("收藏歌单", systemImage: "plus.square.on.square")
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
