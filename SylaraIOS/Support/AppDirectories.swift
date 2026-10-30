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

    static var transferDirectory: URL {
        applicationSupport.appendingPathComponent("Transfers", isDirectory: true)
    }

    static var logsDirectory: URL {
        applicationSupport.appendingPathComponent("Logs", isDirectory: true)
    }

    static var animatedArtworkDirectory: URL {
        applicationSupport.appendingPathComponent("AnimatedArtwork", isDirectory: true)
    }

    /// Lossless copies of media-library songs, ready for exact seeking.
    ///
    /// Songs in the system Music library are only reachable through an
    /// `ipod-library://` URL, which `AVPlayer` cannot seek. They are exported here
    /// once (FLAC → ALAC) and played as ordinary files from then on. The directory
    /// is capped and pruned, so it never grows to the size of the whole library.
    static var mediaCacheDirectory: URL {
        applicationSupport.appendingPathComponent("MediaCache", isDirectory: true)
    }

    static var logFileURL: URL {
        logsDirectory.appendingPathComponent("Sylara.log")
    }

    static func prepare() throws {
        for directory in [
            applicationSupport,
            musicDirectory,
            lyricsDirectory,
            transferDirectory,
            logsDirectory,
            animatedArtworkDirectory,
            mediaCacheDirectory
        ] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // The audio files, the generated lock-screen videos and the log are all
        // reproducible or user-imported media. Backing them up to iCloud would
        // fill the user's quota for no reason, so all three are excluded.
        for directory in [musicDirectory, animatedArtworkDirectory, logsDirectory, mediaCacheDirectory] {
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
