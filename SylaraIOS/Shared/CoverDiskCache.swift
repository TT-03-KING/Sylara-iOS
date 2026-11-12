import CryptoKit
import Foundation

/// Covers kept on disk so a song does not download its picture twice.
///
/// Covers used to live only in memory and in `Song.artworkData`. That meant every
/// launch re-fetched them, and — worse — filling them meant writing to SwiftData,
/// which invalidated the visible list and re-rendered every row. Keeping the bytes
/// in a file keyed by URL leaves the database alone entirely and still survives a
/// restart.
///
/// One budget for all of it: 5 GB, evicted oldest-first. A cover is tens of
/// kilobytes, so in practice this never gets near the limit — the cap is a guard
/// against a pathological account, not a target.
enum CoverDiskCache {
    /// Hard ceiling.
    static let byteLimit: Int64 = 5 * 1024 * 1024 * 1024
    /// Where a trim stops, leaving headroom so it is not run on every write.
    private static let trimTarget: Int64 = 4_400_000_000

    static var directory: URL { AppDirectories.coversDirectory }

    /// Four connections, same as the row loader: a fast scroll should not open
    /// thirty sockets.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: configuration)
    }()

    private static let lock = NSLock()
    private static var isTrimming = false
    /// Only every so often: measuring the directory means listing every file, and
    /// doing that after each of twenty covers is more work than the downloads.
    private static var storesSinceCheck = 0
    private static let storesPerCheck = 50

    // MARK: - Key

    /// A stable file name for a URL.
    ///
    /// Hashed rather than sanitised: covers come from a CDN with query strings and
    /// signed paths, and any character-level escaping scheme would eventually meet
    /// a name it could not map.
    static func key(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(40).description
    }

    private static func fileURL(for url: URL) -> URL {
        directory.appendingPathComponent(key(for: url)).appendingPathExtension("img")
    }

    // MARK: - Read / write

    static func data(for url: URL) async -> Data? {
        let file = fileURL(for: url)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = await Task.detached(priority: .utility) { () -> Data? in
            try? Data(contentsOf: file, options: .mappedIfSafe)
        }.value
        guard let data, !data.isEmpty else { return nil }
        // Marks it as recently used, which is what the trim sorts on.
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: file.path
        )
        return data
    }

    static func store(_ data: Data, from url: URL) async {
        guard !data.isEmpty else { return }
        let file = fileURL(for: url)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            AppLog.log("Cover cache directory failed: \(error.localizedDescription)")
            return
        }
        await Task.detached(priority: .utility) {
            try? data.write(to: file, options: .atomic)
        }.value
        scheduleTrimIfNeeded()
    }

    /// Disk first, then the network. The bytes are stored on the way back.
    static func dataOrFetch(for url: URL) async -> Data? {
        if let hit = await data(for: url) { return hit }
        guard let data = try? await session.data(from: url).0, !data.isEmpty else {
            return nil
        }
        guard data.count <= 8 * 1024 * 1024 else { return nil }
        await store(data, from: url)
        return data
    }

    /// Drops one entry — used when the bytes turn out not to be an image.
    static func remove(for url: URL) async {
        let file = fileURL(for: url)
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: file)
        }.value
    }

    // MARK: - Budget

    /// Runs the trim in the background, at most one at a time.
    ///
    /// Checking the total size on every stored cover would mean enumerating the
    /// directory after each one; the trim is only worth starting when there is a
    /// real chance the budget is close.
    private static func scheduleTrimIfNeeded() {
        lock.lock()
        storesSinceCheck += 1
        let due = storesSinceCheck >= storesPerCheck
        if due { storesSinceCheck = 0 }
        if isTrimming || !due {
            lock.unlock()
            return
        }
        isTrimming = true
        lock.unlock()

        Task.detached(priority: .background) {
            let total = directorySize()
            if total > byteLimit {
                AppLog.log("Cover cache over budget at \(total / 1_048_576)MB, trimming")
                trim(to: trimTarget)
            }
            lock.lock()
            isTrimming = false
            lock.unlock()
        }
    }

    /// Called once at launch, so a cache that grew while the app was closed (or
    /// under an older build with no cap) is brought back under budget.
    static func trimOnLaunch() {
        lock.lock()
        if isTrimming {
            lock.unlock()
            return
        }
        isTrimming = true
        lock.unlock()

        Task.detached(priority: .background) {
            defer {
                lock.lock()
                isTrimming = false
                lock.unlock()
            }
            let total = directorySize()
            guard total > trimTarget else { return }
            AppLog.log("Cover cache at launch: \(total / 1_048_576)MB")
            trim(to: trimTarget)
        }
    }

    static func totalBytes() async -> Int64 {
        await Task.detached(priority: .utility) { directorySize() }.value
    }

    static func clear() async {
        await Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ) else { return }
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }.value
    }

    // MARK: - Implementation

    private static func directorySize() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for file in files {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    /// Deletes oldest-accessed files until the total is back under `target`.
    private static func trim(to target: Int64) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }

        var entries: [(url: URL, date: Date, size: Int64)] = []
        entries.reserveCapacity(files.count)
        for file in files {
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey]
            )
            entries.append((
                file,
                values?.contentModificationDate ?? .distantPast,
                Int64(values?.fileSize ?? 0)
            ))
        }

        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > target else { return }

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            guard total > target else { break }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
        AppLog.log("Cover cache trimmed to \(total / 1_048_576)MB")
    }
}
