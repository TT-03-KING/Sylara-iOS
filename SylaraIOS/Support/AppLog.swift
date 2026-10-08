import Foundation

enum AppLog {
    private static let queue = DispatchQueue(label: "com.sylara.ios.log")

    static func log(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"

        queue.async {
            print(line, terminator: "")
            do {
                try AppDirectories.prepare()
                if !FileManager.default.fileExists(atPath: AppDirectories.logFileURL.path) {
                    _ = FileManager.default.createFile(
                        atPath: AppDirectories.logFileURL.path,
                        contents: nil
                    )
                }
                let handle = try FileHandle(forWritingTo: AppDirectories.logFileURL)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                if let data = line.data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            } catch {
                print("[SylaraLog] \(error.localizedDescription)")
            }
        }
    }

    static func exportData() throws -> Data {
        try queue.sync {
            try AppDirectories.prepare()
            guard FileManager.default.fileExists(atPath: AppDirectories.logFileURL.path) else {
                return Data("Sylara log is empty.\n".utf8)
            }
            return try Data(contentsOf: AppDirectories.logFileURL)
        }
    }
}
