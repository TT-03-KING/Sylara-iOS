import Foundation

enum AppDirectories {
    static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Sylara", isDirectory: true)
    }

    static var musicDirectory: URL {
        applicationSupport.appendingPathComponent("Music", isDirectory: true)
    }

    static var lyricsDirectory: URL {
        applicationSupport.appendingPathComponent("Lyrics", isDirectory: true)
    }

    static var logsDirectory: URL {
        applicationSupport.appendingPathComponent("Logs", isDirectory: true)
    }

    static var animatedArtworkDirectory: URL {
        applicationSupport.appendingPathComponent("AnimatedArtwork", isDirectory: true)
    }

    /// User-chosen page background images.
    ///
    /// One file at a time (the currently selected one), stored here rather than
    /// in `UserDefaults`: a photo is hundreds of kilobytes and would bloat the
    /// settings file it was base64-encoded into.
    static var backgroundsDirectory: URL {
        applicationSupport.appendingPathComponent("Backgrounds", isDirectory: true)
    }

    /// Downloaded covers, keyed by URL and capped by `CoverDiskCache`.
    ///
    /// Outside the database on purpose: a cover is not user data, and writing one
    /// into SwiftData invalidated every visible list row.
    static var coversDirectory: URL {
        applicationSupport.appendingPathComponent("Covers", isDirectory: true)
    }

    /// 在线歌曲的后台整曲下载缓存（精确 seek 用）。
    ///
    /// 放 Caches 而不是 ApplicationSupport：这不是用户数据，系统在磁盘紧张时
    /// 可以自行回收；App 自己也按预算淘汰（见 `AudioPlayerService`）。
    static var streamCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SylaraStreamCache", isDirectory: true)
    }

    static var logFileURL: URL {
        logsDirectory.appendingPathComponent("Sylara.log")
    }

    static func prepare() throws {
        for directory in [
            applicationSupport,
            musicDirectory,
            lyricsDirectory,
            logsDirectory,
            animatedArtworkDirectory,
            backgroundsDirectory,
            coversDirectory
        ] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // Reclaims the local song copies an earlier build kept so it could seek
        // media-library files exactly. Precise timing on the asset made them
        // unnecessary, and they could occupy gigabytes. Removing the directory here
        // means the space comes back on the next launch without the user having to
        // find a settings screen that no longer exists.
        let legacyMediaCache = applicationSupport.appendingPathComponent("MediaCache", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyMediaCache.path) {
            try? FileManager.default.removeItem(at: legacyMediaCache)
        }
        // The audio files, the generated lock-screen videos and the log are all
        // reproducible or user-imported media. Backing them up to iCloud would
        // fill the user's quota for no reason, so all three are excluded.
        for directory in [
            musicDirectory,
            animatedArtworkDirectory,
            logsDirectory,
            coversDirectory
        ] {
            var target = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do {
                try target.setResourceValues(values)
            } catch {
                // Silent failure is invisible until the user's iCloud quota is
                // gone. Logged directly rather than through `AppLog`, which
                // itself calls `prepare()`.
                print(
                    "[Sylara] Failed to exclude \(directory.lastPathComponent) from backup: \(error.localizedDescription)"
                )
            }
        }
    }
}
