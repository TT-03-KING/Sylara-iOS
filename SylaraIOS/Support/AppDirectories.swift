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
            animatedArtworkDirectory
        ] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var musicDirectory = musicDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? musicDirectory.setResourceValues(values)
    }
}
