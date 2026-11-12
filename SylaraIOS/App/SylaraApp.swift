import SwiftData
import SwiftUI

@main
struct SylaraApp: App {
    @State private var settings: AppSettings
    @State private var library: LibraryStore
    @State private var lyricsService: LyricsService
    @State private var onlineService: OnlineMusicService
    @State private var player: AudioPlayerService

    private let container: ModelContainer

    init() {
        AppLog.log(
            "App launched, version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "unknown")"
        )
        let settings = AppSettings()
        let container = LibraryStore.makeContainer()
        let library = LibraryStore(container: container)
        let lyricsService = LyricsService()
        let onlineService = OnlineMusicService(settings: settings)
        let player = AudioPlayerService(
            library: library,
            lyricsService: lyricsService,
            onlineService: onlineService
        )
        library.onMediaLibrarySongsDeleted = { [weak player] songs in
            player?.handleDeletedSongs(songs)
        }

        _settings = State(initialValue: settings)
        _library = State(initialValue: library)
        _lyricsService = State(initialValue: lyricsService)
        _onlineService = State(initialValue: onlineService)
        _player = State(initialValue: player)
        self.container = container

        library.prepare()
        let songs = (try? library.fetchSongs()) ?? []
        player.restoreLastSessionImmediately(from: songs)
        MediaLibraryService.startObservingLibraryChanges()

        // Warm the online shelf while the launch screen is still up.
        //
        // Opening 在线 used to show a spinner and then the content, every time,
        // because the home had never been fetched. Starting the request here
        // means the first visit usually has it already; the request is skipped
        // entirely when the feature is off or nobody is signed in.
        if settings.onlineSearchEnabled {
            Task { @MainActor in
                await onlineService.loadHome()
            }
        }

        // Bring the cover cache back under its 5 GB budget. A cache written by an
        // older build had no limit at all, so this is the only chance to reclaim
        // that space without the user hunting for a settings screen.
        CoverDiskCache.trimOnLaunch()

        // Read the chosen background now, not on first appearance.
        //
        // `PageBackgroundLayer` can draw from cache on its very first frame, but
        // the cache is only filled by that same first read. Without this, each
        // tab's first visit had one frame of the placeholder gradient — the
        // flash seen when switching from 音乐 to 喜爱 for the first time.
        if settings.pageBackgroundStyle != .system {
            Task { @MainActor in
                _ = await BackgroundImageStore.load(name: settings.pageBackgroundImageName)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            LaunchContainerView()
                .environment(settings)
                .environment(library)
                .environment(lyricsService)
                .environment(onlineService)
                .environment(player)
                .modelContainer(container)
                .preferredColorScheme(settings.appearance.colorScheme)
                .tint(settings.tintColor)
        }
    }
}
