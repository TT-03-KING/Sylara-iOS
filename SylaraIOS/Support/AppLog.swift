import Foundation

/// Append-only diagnostic log.
///
/// The original implementation re-ran `AppDirectories.prepare()` (six directory
/// creations) and reopened the file handle on *every* line. Playback logs are
/// frequent, so that was a lot of syscalls for no benefit. The handle is now
/// kept open and the file is rotated once it grows past a fixed size, which also
/// bounds disk use over a long install.
enum AppLog {
    private static let queue = DispatchQueue(label: "com.sylara.ios.log")
    private static let maxBytes = 2_000_000

    // Only touched on `queue`.
    private static var handle: FileHandle?
    private static var bytesWritten = 0
    private static var didPrepareDirectories = false
    private static let timestampFormatter = ISO8601DateFormatter()

    static func log(_ message: String) {
        let timestamp = timestampFormatter.string(from: Date())
        let line = "[\(timestamp)] \(message)\n"

        queue.async {
            print(line, terminator: "")
            write(line)
        }
    }

    private static func write(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        do {
            try ensureReady()
            if bytesWritten + data.count > maxBytes {
                rotate()
                try ensureReady()
            }
            try handle?.write(contentsOf: data)
            bytesWritten += data.count
        } catch {
            // Recover from a broken handle instead of losing every later line.
            handle = nil
            print("[SylaraLog] \(error.localizedDescription)")
        }
    }

    private static func ensureReady() throws {
        if !didPrepareDirectories {
            try AppDirectories.prepare()
            didPrepareDirectories = true
        }
        if handle != nil {
            return
        }
        let url = AppDirectories.logFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
            bytesWritten = 0
        } else {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            bytesWritten = (attributes?[.size] as? Int) ?? 0
        }
        let opened = try FileHandle(forWritingTo: url)
        try opened.seekToEnd()
        handle = opened
    }

    /// Keeps one previous log so a crash report still has context.
    private static func rotate() {
        try? handle?.close()
        handle = nil
        bytesWritten = 0

        let fileManager = FileManager.default
        let url = AppDirectories.logFileURL
        let previous = url.appendingPathExtension("1")
        try? fileManager.removeItem(at: previous)
        try? fileManager.moveItem(at: url, to: previous)
    }

    /// Closes the open handle and deletes both the active log and its rotated
    /// predecessor. Used by "clear all data": leaving the handle open would keep
    /// writing to an unlinked file while the UI claimed the logs were gone.
    static func clearAll() {
        queue.sync {
            try? handle?.close()
            handle = nil
            bytesWritten = 0
            didPrepareDirectories = false
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: AppDirectories.logFileURL)
            try? fileManager.removeItem(
                at: AppDirectories.logFileURL.appendingPathExtension("1")
            )
        }
    }

    static func exportData() throws -> Data {
        try queue.sync {
            // Flush anything written through the open handle.
            try? handle?.synchronize()
            try AppDirectories.prepare()
            guard FileManager.default.fileExists(atPath: AppDirectories.logFileURL.path) else {
                return Data("Sylara log is empty.\n".utf8)
            }
            return try Data(contentsOf: AppDirectories.logFileURL)
        }
    }
}
