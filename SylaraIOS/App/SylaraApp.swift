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
