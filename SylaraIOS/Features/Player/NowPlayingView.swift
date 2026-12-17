import AVKit
import SwiftUI
import UIKit

/// What the player's song menu can present. Mirrors `OnlineSheet`: one enum
/// driving a single `.sheet(item:)` instead of stacked sheet modifiers.
private enum NowPlayingSheet: Identifiable {
    // 数组形态与在线列表的多选共用同一组选择器：选择器本身就该按「一批歌」设计，
    // 单首只是长度为 1 的批次。
    case localPlaylist([Song])
    case onlinePlaylist([OnlineTrack])
    /// Provider track id — the player may be playing a local copy of an online
    /// song, which has no id of its own.
    case comments(String)

    var id: String {
        switch self {
        case .localPlaylist(let songs):
            return "local-" + songs.map(\.id.uuidString).joined(separator: ",")
        case .onlinePlaylist(let tracks):
            return "online-" + tracks.map(\.externalID).joined(separator: ",")
        case .comments(let trackID):
            return "comments-\(trackID)"
        }
    }
}

struct NowPlayingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @Environment(OnlineMusicService.self) private var online
    @Environment(AudioPlayerService.self) private var player
    private let onClose: (() -> Void)?

    @State private var isScrubbing = false
    @State private var scrubProgress = 0.0
    @State private var activePanel: NowPlayingPanel = .none
    @State private var showsOffsetEditor = false
    @State private var backgroundImage: UIImage?
    @State private var backgroundTint: UIColor?
    /// 当前歌曲匹配到的本地动态封面文件（nil = 用静态封面）。
    @State private var motionCoverURL: URL?
    /// 动态封面视频当前是否可显示。未就绪时由静态封面垫底，避免回前台
    /// 解码器重新出帧前露出页面背景闪一下。
    @State private var motionCoverReady = false
    /// The song-action menu's picker sheets. One item-driven sheet, the same
    /// pattern as everywhere else — stacked `.sheet` modifiers on one view are
    /// the trap that makes buttons look dead.
    @State private var sheet: NowPlayingSheet?
    /// 歌手主页：点歌名/歌手那两行弹出，自带一层 NavigationStack。
    @State private var showsArtistPage = false
    /// 多人合作时待选择的歌手列表：非空 = 正在弹选择框。
    @State private var pendingArtistChoice: [String] = []
    /// 用户选中的歌手（覆盖默认的主唱）。
    @State private var chosenArtist: String?
    /// True while a local file is being matched to its provider copy, before
    /// the comment sheet can open.
    @State private var resolvingComments = false
    /// Songs that were searched for and have no online thread. Their comment
    /// button stays grey instead of opening an empty sheet a second time.
    @State private var unavailableCommentSongs: Set<UUID> = []

    init(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            background

            VStack(spacing: 0) {
                ZStack {
                    standardContent
                        // 歌词/队列盖在上面时不能销毁封面：AVPlayerLayer 一旦
                        // 重建就会短暂回落到静态封面，这就是那“一帧”。
                        .opacity(activePanel == .none ? 1 : 0)
                        .allowsHitTesting(activePanel == .none)
                        .accessibilityHidden(activePanel != .none)

                    expandedPanel
                        .opacity(activePanel == .none ? 0 : 1)
                        .allowsHitTesting(activePanel != .none)
                        .accessibilityHidden(activePanel == .none)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomChrome
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The dismiss control floats over the content instead of sitting in
            // its own row. A header row pushed the cover and the song details
            // down far enough that the progress bar clipped them, and the
            // transition into the lyrics panel jumped as a result.
            .overlay(alignment: .top) {
                if activePanel == .none {
                    standardHeader
                } else {
                    compactHeader
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .sheet(item: $sheet) { presented in
            switch presented {
            case .localPlaylist(let songs):
                PlaylistPickerSheet(songs: songs)
            case .onlinePlaylist(let tracks):
                OnlinePlaylistPickerSheet(tracks: tracks)
            case .comments(let trackID):
                // A large sheet rather than a full-screen cover: the system
                // slide-up is eased and interruptible, while the cover appeared
                // abruptly. It still fills the screen, and drag-to-dismiss works.
                SongCommentsView(trackID: trackID)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        }
        .onAppear {
            // Entering the player always closes the keyboard, even if the user
            // was searching right before.
            Self.endSearchEditing()
        }
        .sheet(isPresented: $showsArtistPage, onDismiss: { chosenArtist = nil }) {
            // 播放页不在任何 NavigationStack 里，所以歌手主页放进自己的栈里。
            NavigationStack {
                ArtistDetailView(artistName: chosenArtist ?? player.currentSong?.primaryArtist ?? "")
                    .environment(online)
                    .environment(library)
                    .environment(player)
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        // 多人合作：让用户挑要看哪一位，而不是默认第一位。
        .confirmationDialog(
            "查看哪位歌手",
            isPresented: Binding(
                get: { !pendingArtistChoice.isEmpty },
                set: { if !$0 { pendingArtistChoice = [] } }
            ),
            titleVisibility: .visible
        ) {
            ForEach(pendingArtistChoice, id: \.self) { name in
                Button(name) {
                    chosenArtist = name
                    showsArtistPage = true
                }
            }
        }
        .onDisappear {
            // Closing the player with a finger on the progress bar cancels the
            // drag before its `onEnded` runs, so the preview position would stick
            // and the lyrics would never follow the audio again.
            player.cancelSeekPreview()
            isScrubbing = false
        }
        // `isScrubbing` drives the readout: while it is true the times show the
        // pointer's position, not the audio's. A drag cancelled by anything other
        // than a touch-up never runs `onEnded`, and the readout then kept showing
        // the drop point for the rest of the song — "the bar says 2:13" while the
        // sound was elsewhere. The player owns the real state, so the view follows
        // it.
        .onChange(of: player.isPreviewingSeek) { _, previewing in
            if !previewing {
                isScrubbing = false
            }
        }
        // The player's mode control and the queue panel write `player.playbackMode`,
        // and Settings shows the same value as the default. Copying it back keeps
        // one entry point from silently disagreeing with the others.
        .onChange(of: player.playbackMode) { _, mode in
            if settings.defaultPlaybackMode != mode {
                settings.defaultPlaybackMode = mode
            }
        }
    }

    /// Apple Music keeps the chrome out of the cover's way: the dismiss control
    /// floats over the top of the layout instead of occupying a row of its own,
    /// and the "now playing / queue" caption sits just under the artwork. Taking
    /// a whole header row used to push the cover and the song details far enough
    /// down that the bottom chrome clipped them.
    private var standardHeader: some View {
        HStack {
            Button {
                closePlayer()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: Self.headerControlSide, height: Self.headerControlSide)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起播放界面")

            Spacer()

            // The song's own actions, one tap from wherever playback is
            // controlled — reaching back to a list row to favourite the song
            // being heard was a detour only the queue offered.
            if let song = player.currentSong {
                Menu {
                    nowPlayingActions(song)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .bold))
                        .frame(width: Self.headerControlSide, height: Self.headerControlSide)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("歌曲操作")
            }
        }
        .padding(.horizontal, Sp.playerGutter)
        .padding(.top, Self.headerTopPadding)
    }

    /// The current song's entries: local favourite and local playlist for every
    /// song, the provider's like and playlists for a streamed one. Mirrors the
    /// long-press menu on the list rows, so the same verb means the same thing
    /// wherever it appears.
    @ViewBuilder
    private func nowPlayingActions(_ song: Song) -> some View {
        Button {
            library.toggleFavorite(song)
        } label: {
            Label(
                song.isFavorite ? "取消喜爱" : "加入喜爱",
                systemImage: song.isFavorite ? "heart.slash" : "heart"
            )
        }

        Button {
            sheet = .localPlaylist([song])
        } label: {
            Label("加入本地歌单", systemImage: "music.note.list")
        }

        if let track = onlineTrack(for: song), online.session.isLoggedIn {
            Divider()
            // No separate "收藏到我喜欢" entry: the favourite toggle above
            // already writes 网易云 (that is what `onFavoriteToggled` does), so
            // the extra row only ever offered to like a song that was already
            // liked. Playlists stay, because adding to another playlist is a
            // repeatable action rather than a state.
            Button {
                sheet = .onlinePlaylist([track])
            } label: {
                Label("加入在线歌单", systemImage: "text.badge.plus")
            }
        }
    }

    /// Rebuilds the provider track from the stored row — the player only ever
    /// holds a `Song`, and the online actions speak in `OnlineTrack`s.
    private func onlineTrack(for song: Song) -> OnlineTrack? {
        guard song.source == .online, let externalID = song.externalID else { return nil }
        return OnlineTrack(
            providerID: song.onlineProviderID ?? "netease",
            externalID: externalID,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            artworkURL: song.onlineArtworkURL.flatMap { URL(string: $0) }
        )
    }

    private var compactHeader: some View {
        HStack(spacing: Sp.m) {
            compactArtwork
                // Same cross-fade as the large cover: key by the song so the
                // swap animates instead of snapping.
                .id(player.currentSong?.id)
                .transition(.opacity)
            compactSongDetails
                .id(player.currentSong?.id)
                .transition(.opacity)

            Spacer(minLength: Sp.xs)

            // One row, sharing the trailing edge, so the offset editor cannot
            // drift over the dismiss button the way a floating overlay did.
            // The offset editor and the speed/sleep menu belong to the lyrics
            // panel: inside 播放队列 they opened a lyric-offset editor for a
            // panel that shows no lyrics, which read as a dead button. The
            // queue panel therefore only offers "close".
            HStack(spacing: Sp.xs) {
                if activePanel == .lyrics {
                    optionsMenu

                    Button {
                        showsOffsetEditor = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .minimumHitTarget()
                    .accessibilityLabel("调整歌词时间轴")
                }

                Button {
                    withAnimation(Motion.panel) {
                        activePanel = .none
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .minimumHitTarget()
                .accessibilityLabel("收起当前面板")
            }
        }
        .padding(.horizontal, Sp.playerGutter)
        // Sits below the safe area with room to spare: the lyric list starts
        // under this row, so pushing it down would push the first line out of
        // view, and pulling it up would collide with the status bar.
        .padding(.top, Self.compactHeaderTopPadding)
        .padding(.bottom, Sp.m)
        .animation(.easeInOut(duration: 0.4), value: player.currentSong?.id)
    }

    /// Speed and sleep timer. Both are "how the song plays" rather than "where in
    /// the song", so they sit beside the lyric offset instead of in the transport
    /// row, which has no room left.
    private var optionsMenu: some View {
        Menu {
            Section("播放速度") {
                ForEach(Self.playbackRates, id: \.self) { value in
                    Button {
                        player.setRate(value)
                    } label: {
                        if abs(player.rate - value) < 0.001 {
                            Label(Self.rateTitle(value), systemImage: "checkmark")
                        } else {
                            Text(Self.rateTitle(value))
                        }
                    }
                }
            }

            Section("定时停止") {
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) 分钟后") {
                        player.setSleepTimer(minutes: minutes)
                    }
                }
                if player.sleepTimerEndDate != nil {
                    // The timer has fired mid-song: playback stops when this
                    // track ends, so say that instead of implying an instant stop.
                    if player.stopAfterCurrentTrack {
                        Label("本曲播完后停止", systemImage: "moon.zzz.fill")
                            .foregroundStyle(.secondary)
                            .font(.footnote)
                    }
                    Button("取消定时", role: .destructive) {
                        player.cancelSleepTimer()
                    }
                }
            }
        } label: {
            Image(systemName: optionsIcon)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .minimumHitTarget()
        .accessibilityLabel("播放速度与定时停止")
    }

    private var optionsIcon: String {
        if player.sleepTimerEndDate != nil {
            return "moon.zzz.fill"
        }
        if abs(player.rate - 1) > 0.001 {
            return "gauge.with.dots.needle.33percent"
        }
        return "ellipsis"
    }

    private static let playbackRates: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    private static func rateTitle(_ value: Double) -> String {
        value == 1 ? "正常" : String(format: "%.2g×", value)
    }

    private var standardContent: some View {
        // The cover is measured against the space the bottom chrome leaves over,
        // not against a fixed width. A 380pt cover used to push the song details
        // underneath the bottom chrome on every phone narrower than a Max, which
        // read as a layout that had come apart.
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: Sp.m) {
                    largeArtwork(side: coverSide(in: geometry.size))
                    nowPlayingCaption
                    largeSongDetails
                        .padding(.top, 14) // 标题部分下移，拉近与进度条的距离
                }
                .frame(maxWidth: .infinity)
                // Clears the floating dismiss control, then centres the block in
                // whatever room is left so a large screen does not stretch the
                // gaps around the cover.
                .padding(.top, Self.coverTopInset)
                .padding(.horizontal, Sp.playerGutter)
                .frame(minHeight: geometry.size.height, alignment: .center)
                // Keyed by the song: a switch swaps the whole block for a new
                // copy, and the opacity transition turns the hard swap into a
                // cross-fade instead of the artwork and title snapping apart.
                .id(player.currentSong?.id)
                .transition(.opacity)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .animation(.easeInOut(duration: 0.4), value: player.currentSong?.id)
        }
    }

    /// "正在播放" and the queue name read as a caption under the artwork, so the
    /// cover keeps the vertical space.
    private var nowPlayingCaption: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text("正在播放")
                    .font(.footnote)
                    .foregroundStyle(settings.playerTextColor.opacity(0.62))
                if let badge = streamQualityBadge {
                    Text(badge.text)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badge.textColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(badge.color))
                }
            }
            Text(player.queueTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(settings.playerTextColor)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    /// 在线歌曲的音质徽标：最高档金标，其次银标、铜标，普通音质灰标。
    /// 本地歌曲（currentStreamQuality 为 nil）不显示。
    private var streamQualityBadge: (text: String, color: Color, textColor: Color)? {
        switch player.currentStreamQuality {
        case "hires":
            // 金 · Hi-Res
            return ("Hi-Res", Color(red: 1.0, green: 0.80, blue: 0.15), .black)
        case "lossless":
            // 银 · 无损
            return ("无损", Color(red: 0.82, green: 0.82, blue: 0.85), .black)
        case "exhigh":
            // 铜 · 320K
            return ("320K", Color(red: 0.80, green: 0.52, blue: 0.25), .white)
        case "standard", "outer":
            // 灰 · 128K
            return ("128K", Color.white.opacity(0.28), settings.playerTextColor.opacity(0.8))
        default:
            return nil
        }
    }

    /// Side of the square cover: the largest value that still leaves room for the
    /// floating dismiss control above it and the caption plus song details below
    /// it.
    private func coverSide(in size: CGSize) -> CGFloat {
        let widthLimit = size.width - Sp.playerGutter * 2
        let heightLimit = size.height - Self.coverTopInset - Self.textBlockHeight
        return max(Self.minCoverSide, min(Self.maxCoverSide, min(widthLimit, heightLimit)))
    }

    private static let maxCoverSide: CGFloat = 392
    private static let minCoverSide: CGFloat = 150
    /// What the caption, the song details and the gaps around them need. Holding
    /// this back keeps the cover from taking their space; the player only scrolls
    /// when the text itself grows past it.
    ///
    /// 120 的由来：歌词行 18pt 常驻槽位 + 进度条/按钮的下移让底部区域比
    /// 旧版高约 15pt，GeometryReader 的剩余高度随之变小，封面跟着缩了一截；
    /// 字号缩小后文字块实际只需 ~125pt，这里把差额还给封面，恢复大封面。
    private static let textBlockHeight: CGFloat = 120

    /// Room above the cover for the floating dismiss control, plus breathing
    /// space. The control is an overlay, so without this the cover starts at the
    /// very top of the safe area and its corner collides with the button.
    private static let headerControlSide: CGFloat = 38
    private static let headerTopPadding: CGFloat = Sp.s
    private static let coverTopInset: CGFloat = headerTopPadding + headerControlSide + Sp.xl

    private var expandedPanel: some View {
        Group {
            switch activePanel {
            case .lyrics:
                LyricsView(
                    showsOffsetEditor: $showsOffsetEditor,
                    onReturnToCover: {
                        withAnimation(Motion.panel) { activePanel = .none }
                    }
                )
            case .queue:
                PlaybackQueueContent(showsNowPlayingHeader: false)
            case .none:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The panel starts under the floating compact header rather than behind
        // it, so the first lyric line is never hidden.
        .padding(.top, Self.compactHeaderTotalHeight)
    }

    /// Slightly below the bare safe-area inset. With a short Chinese title the
    /// compact row has less text to fill it, so sitting flush under the status
    /// bar made the whole row read as cramped and oversized. The lyric panel is
    /// inset by `compactHeaderTotalHeight`, so it follows this value.
    private static let compactHeaderTopPadding: CGFloat = Sp.xxl

    /// Height of the compact header's own row: the artwork and its two lines.
    static let compactHeaderRowHeight: CGFloat = 54

    /// Everything the floating compact header occupies from the top of the safe
    /// area. Panels inset by exactly this much. The row and the inset used to be
    /// two independently written numbers that disagreed, which let the header sit
    /// on top of the first lyric line.
    static var compactHeaderTotalHeight: CGFloat {
        compactHeaderTopPadding + compactHeaderRowHeight + Sp.m
    }
    private var bottomChrome: some View {
        VStack(spacing: CGFloat(settings.playerBottomSpacing)) {
            progressPanel
            playbackControls
            actionRow
        }
        .padding(.horizontal, Sp.playerGutter)
        // 标题与进度条的间距收紧（原为 Sp.l + 2）；进度条与播放按钮保持原位
        .padding(.top, Sp.s + 2)
        .padding(.bottom, Sp.xxl - Sp.xxs)
    }
    private var background: some View {
        GeometryReader { geometry in
            ZStack {
                if player.currentSong != nil {
                    let baseColor = backgroundTint
                        ?? UIColor(red: 0.08, green: 0.10, blue: 0.12, alpha: 1)
                    Color(uiColor: baseColor)

                    if let backgroundImage {
                        Image(uiImage: backgroundImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .opacity(0.96)
                            .clipped()
                            // One light scrim so text stays legible, instead of a
                            // heavy one plus a gradient that stacked past 75% dark
                            // at the bottom.
                            .overlay(Color.black.opacity(0.10))
                            .transition(.opacity)
                    }

                    LinearGradient(
                        colors: [
                            Color.clear,
                            Color(uiColor: baseColor).opacity(0.06),
                            Color(uiColor: baseColor).opacity(0.22)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    Color.black
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // The new cover's tint and picture arrive after the switch; fading
            // them in keeps the backdrop from snapping under the cross-fading
            // artwork.
            .animation(.easeInOut(duration: 0.4), value: backgroundImage)
        }
        .ignoresSafeArea()
        .task(id: player.currentSong?.id) {
            await loadBackground()
        }
    }

    private func loadBackground() async {
        guard let song = player.currentSong else {
            backgroundTint = nil
            backgroundImage = nil
            return
        }
        let tint = await ArtworkImageCache.shared.colorAsync(for: song)
        guard !Task.isCancelled else { return }
        backgroundTint = tint
        let image = await ArtworkImageCache.shared.blurredImageAsync(for: song)
        guard !Task.isCancelled else { return }
        backgroundImage = image
    }

    private func largeArtwork(side: CGFloat) -> some View {
        ZStack {
            ArtworkView(
                song: player.currentSong,
                cornerRadius: Rd.artworkLarge,
                symbolScale: 0.20,
                maxSide: 900
            )
            // 动态封面视频就绪前由静态封面垫底；就绪后隐藏静态封面让视频
            // 直接盖上来。回前台时 AVPlayerLayer 重新出帧期间（网易云兜底的
            // 单关键帧 MP4 尤其需要重新解码）也不会露出页面背景。
            .opacity(motionCoverURL == nil || !motionCoverReady ? 1 : 0)

            if let motionCoverURL {
                MotionCoverPlayerView(url: motionCoverURL) { ready in
                    // 只升不降：首帧出来后，下拉锁屏 / 回前台时
                    // isReadyForDisplay 的瞬时 false 不能把静态封面换回来，
                    // 否则静态图（首帧）替换正在播放的动画帧，会闪一下。
                    if ready, !motionCoverReady {
                        motionCoverReady = true
                    }
                }
                .id(motionCoverURL)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        // An explicit square: the artwork already keeps its own 1:1 ratio, and a
        // second ratio modifier on top of it left the height up to the layout
        // instead of the player.
        .frame(width: side, height: side)
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: Rd.artworkLarge, style: .continuous))
        .shadow(color: .black.opacity(0.42), radius: 32, y: 16)
        // 动态封面是 UIViewRepresentable，底层 UIView 会在 UIKit 命中测试里
        // 截住点击；而它出现时静态封面是 opacity 0。挂在 ZStack 上的
        // onTapGesture 因此拿不到触摸，表现就是"动态封面出来后点封面没反应"。
        // 显式给封面命中形状，并盖一层置顶的纯 SwiftUI 透明点击层兜底。
        .contentShape(Rectangle())
        .overlay {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    togglePanel(.lyrics)
                }
        }
        // 打开播放页时封面从上方落下、关闭时向上收回：纯竖直方向，不再沿
        // "迷你条(左下) → 大封面(中上)"的对角线飞行。与页面本体从底部升起
        // 形成对向运动，进场更有"合拢"的感觉。
        .transition(
            .offset(y: -140)
                .combined(with: .opacity)
        )
        .task(id: motionCoverTaskID) {
            await loadMotionCover()
        }
    }

    private var motionCoverTaskID: String {
        let songID = player.currentSong?.id.uuidString ?? "-"
        return "\(songID)-\(settings.motionArtworkEnabled)"
    }

    private func loadMotionCover() async {
        // 命中本地缓存的封面立即展示；不要先退回静态封面再异步取一次。
        let cachedCover = MotionCoverStore.cachedFileURL(for: player.currentSong?.id)
        if cachedCover != motionCoverURL {
            motionCoverReady = false
        }
        motionCoverURL = cachedCover
        guard settings.motionArtworkEnabled,
              UIDevice.current.userInterfaceIdiom == .phone,
              let song = player.currentSong,
              !UIAccessibility.isReduceMotionEnabled else { return }
        // 低电量模式不发网络请求。
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return }
        let query = MotionCoverQuery(
            songID: song.id,
            title: song.title,
            artist: song.displayArtist,
            album: song.album,
            duration: song.duration
        )
        var url = await MotionCoverStore.shared.asset(for: query)
        // Apple Music 没有可用 motion video 时，尝试网易云自家动态封面。
        if url == nil,
           !ProcessInfo.processInfo.isLowPowerModeEnabled {
            do {
                if let remoteURL = try await online.dynamicCoverURL(
                    externalID: song.externalID,
                    providerID: song.onlineProviderID,
                    isOnline: song.source == .online,
                    title: song.title,
                    artist: song.displayArtist,
                    duration: song.duration
                ) {
                    url = await MotionCoverStore.shared.cacheRemoteCover(for: song.id, from: remoteURL)
                } else {
                    AppLog.log("Motion cover netease dynamic cover absent: \(song.title)")
                }
            } catch {
                AppLog.log("Motion cover netease dynamic cover failed: \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled, player.currentSong?.id == song.id else { return }
        motionCoverURL = url
        // 播放页先拿到动态封面文件时，让锁屏 payload 重建一次：签名里带上了
        // "动态封面是否可用"，NowPlayingService 会生成新的 animated artwork，
        // 锁屏才能共享这个文件（否则会一直沿用之前生成的静态循环视频）。
        if url != nil {
            player.refreshNowPlayingMotionCover()
        }
    }

    private var compactArtwork: some View {
        ArtworkView(
            song: player.currentSong,
            cornerRadius: Rd.chip,
            symbolScale: 0.22,
            maxSide: 220
        )
        .frame(width: 54, height: 54)
        .transition(.opacity)
    }

    private var largeSongDetails: some View {
        HStack(alignment: .center, spacing: 16) {
            // 歌名 + 歌手整块可点：进歌手主页（当前歌手名搜到的第一位）。
            Button {
                handleArtistTap()
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(player.currentSong?.title ?? "未在播放")
                        .font(.system(
                            size: 20,
                            weight: settings.fontWeight(settings.playerTextWeight),
                            design: .rounded
                        ))
                        .foregroundStyle(settings.playerTextColor)
                        .lineLimit(2)
                    Text(player.currentSong?.displayArtist ?? "Sylara")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(settings.playerTextColor.opacity(0.74))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                player.toggleCurrentFavorite()
            } label: {
                Image(systemName: player.currentSong?.isFavorite == true ? "star.fill" : "star")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(player.currentSong?.isFavorite == true ? Color.yellow : settings.playerTextColor)
                    // A hairline ring instead of a filled disc: it keeps the
                    // button present without competing with the artwork.
                    .frame(width: 36, height: 36)
                    .background(
                        Circle().stroke(settings.playerTextColor.opacity(0.22), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .minimumHitTarget()
            .accessibilityLabel(player.currentSong?.isFavorite == true ? "取消星标" : "添加星标")
        }
    }

    private var compactSongDetails: some View {
        Button {
            handleArtistTap()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(player.currentSong?.title ?? "未在播放")
                    .font(.system(
                        size: 15,
                        weight: settings.fontWeight(settings.playerTextWeight)
                    ))
                    .foregroundStyle(settings.playerTextColor)
                    .lineLimit(1)
                Text(player.currentSong?.displayArtist ?? "Sylara")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(settings.playerTextColor.opacity(0.74))
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The progress bar's slot in the layout. The bar itself is drawn and
    /// tracked by `ProgressScrubber`, which keeps the 12 pt track centred here
    /// and owns the touch handling.
    private static let scrubSlotHeight: CGFloat = 24

    /// Size of the elapsed / remaining readout. Steady at the larger size instead
    /// of growing on touch-down, so the row never changes height while scrubbing.
    private static let timeReadoutSize: CGFloat = 17

    /// 进度条上方当前歌词行的固定槽位。用固定高度而不是 minHeight：
    /// minHeight 槽位在无歌词时塌缩为 0，歌词一出现底部区域突然变高，
    /// 封面的高度预算被挤掉一块就会缩小并带动整体上移重新居中。
    /// 固定占位让上下两层的高度预算恒定，布局静止。
    private var currentLyricLine: some View {
        ZStack {
            if activePanel != .lyrics,
               player.lyricsState == .available,
               !player.lyricsDocument.lines.isEmpty,
               let index = player.lyricsDocument.stableLineIndex(at: player.currentTime),
               player.lyricsDocument.lines.indices.contains(index) {
                let text = player.lyricsDocument.lines[index].text
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(text)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(settings.playerTextColor.opacity(0.82))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(height: Self.lyricLineSlotHeight)
    }

    /// 歌词行固定槽位高度：恒定占位，布局不随歌词有无而重排。
    private static let lyricLineSlotHeight: CGFloat = 18

    private var progressPanel: some View {
        // Tight spacing between the bar and the readout: Apple Music keeps these
        // two lines almost touching, and a wide gap reads as a broken group.
        VStack(spacing: 2) {
            currentLyricLine

            ProgressScrubber(
                progress: isScrubbing ? scrubProgress : player.progress,
                trackColor: settings.playerTextColor.opacity(0.24),
                fillColor: settings.playerTextColor.opacity(0.92),
                onScrubBegan: {
                    isScrubbing = true
                },
                onPreview: { ratio in
                    scrubProgress = ratio
                    player.previewSeek(to: ratio * max(player.duration, 0))
                },
                onCommit: { ratio in
                    let target = ratio * max(player.duration, 0)
                    AppLog.log(
                        "Scrub end: ratio=\(String(format: "%.4f", ratio)) "
                            + "duration=\(String(format: "%.2f", player.duration)) "
                            + "target=\(String(format: "%.2f", target))"
                    )
                    scrubProgress = ratio
                    player.seek(to: target)
                    isScrubbing = false
                },
                onCancel: {
                    player.cancelSeekPreview()
                    isScrubbing = false
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: Self.scrubSlotHeight)

            HStack {
                Text(timeText(isScrubbing ? scrubProgress * player.duration : player.currentTime))
                    .font(.system(size: Self.timeReadoutSize, weight: .semibold).monospacedDigit())
                Spacer()
                Text(remainingTimeText(
                    isScrubbing ? scrubProgress * player.duration : player.currentTime,
                    duration: player.duration
                ))
                .font(.system(size: Self.timeReadoutSize, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(settings.playerTextColor.opacity(0.72))
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 44) {
            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(settings.playerTextColor)
                    .frame(width: 54, height: 54)
            }

            Button {
                player.togglePlayPause()
            } label: {
                // No container behind the glyph: the three controls read as one
                // group of equal weight, the way Apple Music draws them.
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(settings.playerTextColor)
                    .frame(width: 54, height: 54)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .animation(Motion.panel, value: player.isPlaying)
            }

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(settings.playerTextColor)
                    .frame(width: 54, height: 54)
            }
        }
        .buttonStyle(.plain)
    }

    /// False only when the current song has been searched for and has no
    /// thread online. Written without `Optional.map`: in a file that imports
    /// SwiftUI that spelling has collided with the `Optional: Gesture`
    /// overload before.
    private var hasCommentThread: Bool {
        guard let song = player.currentSong else { return false }
        return !unavailableCommentSongs.contains(song.id)
    }

    private var actionRow: some View {
        let hasComments = hasCommentThread
        return HStack(spacing: Sp.xxl) {
            // 每首歌都有评论区：在线歌曲带 id，本地文件先按歌名/歌手/时长在
            // 在线库里找到同一个录音，再打开它的评论。歌词统一从封面点进。
            // 确认找不到对应歌曲后按钮变灰并禁用，不再每次点都等一次搜索。
            NowPlayingActionButton(
                systemImage: "quote.bubble",
                accessibilityLabel: hasComments ? "评论" : "这首歌没有在线评论",
                isActive: resolvingComments,
                isEnabled: hasComments
            ) {
                Task { await openComments() }
            }

            RoutePickerButton()

            NowPlayingActionButton(
                systemImage: "list.bullet",
                accessibilityLabel: "播放队列",
                isActive: activePanel == .queue
            ) {
                togglePanel(.queue)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Opens the comment sheet for whatever is playing.
    ///
    /// An online song answers with its own id. A local file has none, so the
    /// provider is searched for the same recording (title, artist, album,
    /// length) and that thread is used — a rip and the streamed copy are one
    /// song, and the comments belong to the song, not to the file.
    private func openComments() async {
        guard let song = player.currentSong, !resolvingComments else { return }
        resolvingComments = true
        defer { resolvingComments = false }
        switch await online.commentLookup(for: song) {
        case .track(let trackID):
            sheet = .comments(trackID)
        case .unavailable:
            unavailableCommentSongs.insert(song.id)
        case .failed:
            // Transient: leave the button alone so a retry is possible. No
            // toast — it used to cover the top of the player for a lookup the
            // user had already given up on.
            break
        }
    }

    private func togglePanel(_ panel: NowPlayingPanel) {
        withAnimation(Motion.panel) {
            activePanel = activePanel == panel ? .none : panel
        }
    }

    /// 点歌名/歌手进歌手主页。多人合作时弹选择框让用户挑一位；单人直接进。
    private func handleArtistTap() {
        let artists = player.currentSong?.artistList ?? []
        if artists.count > 1 {
            pendingArtistChoice = artists
        } else {
            showsArtistPage = true
        }
    }

    private func closePlayer() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func timeText(_ value: TimeInterval) -> String {
        let safeValue = value.isFinite ? max(0, value) : 0
        let total = Int(safeValue.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func remainingTimeText(_ current: TimeInterval, duration: TimeInterval) -> String {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeCurrent = current.isFinite ? min(max(0, current), safeDuration) : 0
        let total = Int(max(0, safeDuration - safeCurrent).rounded())
        return String(format: "-%d:%02d", total / 60, total % 60)
    }
}

private struct NowPlayingActionButton: View {
    @Environment(AppSettings.self) private var settings

    let systemImage: String
    let accessibilityLabel: String
    let isActive: Bool
    /// A disabled slot stays in the row (the other two must not move) but is
    /// dimmed, which is how "this song has no comments" is said without a
    /// toast.
    var isEnabled = true
    let action: () -> Void

    /// Fixed glyph size. The tap area stays at the minimum comfortable size, but
    /// the visual weight matches the transport controls rather than a big slab.
    /// Not `private`: `RoutePickerButton` matches these so all three slots in the
    /// row are identical.
    static let glyphSize: CGFloat = 26
    static let frameSide: CGFloat = Hit.minimum

    var body: some View {
        let backgroundStyle = isActive && isEnabled
            ? AnyShapeStyle(settings.playerTextColor.opacity(0.16))
            : AnyShapeStyle(Color.clear)
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: Self.glyphSize, weight: .semibold))
                .foregroundStyle(settings.playerTextColor.opacity(isEnabled ? 1 : 0.28))
                .frame(width: Self.frameSide, height: Self.frameSide)
                .background(backgroundStyle, in: Circle())
                .overlay {
                    Circle()
                        .stroke(
                            isActive && isEnabled
                                ? settings.playerTextColor.opacity(0.18)
                                : Color.clear,
                            lineWidth: 0.7
                        )
                }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct RoutePickerButton: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        // The real picker fills the whole slot so the tap area matches the other
        // two buttons, and it is drawn with a clear tint so only the matching
        // SF Symbol on top is visible. (An invisible view is not tappable, which
        // is why hiding the picker behind a fake icon never worked.)
        ZStack {
            RoutePickerRepresentable()
                .frame(width: NowPlayingActionButton.frameSide, height: NowPlayingActionButton.frameSide)

            Image(systemName: "airplayaudio")
                .font(.system(
                    size: NowPlayingActionButton.glyphSize,
                    weight: .semibold
                ))
                .foregroundStyle(settings.playerTextColor)
                .frame(width: NowPlayingActionButton.frameSide, height: NowPlayingActionButton.frameSide)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("选择播放设备")
    }
}

private struct RoutePickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private enum NowPlayingPanel: Equatable {
    case none
    case lyrics
    case queue
}
