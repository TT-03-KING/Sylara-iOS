import AVFoundation
import Foundation

/// Lossless local copies of media-library songs.
///
/// ## Why this exists
///
/// A song from the system Music library is reachable only through an
/// `ipod-library://` URL. `AVPlayer` accepts it and plays it, but it cannot seek:
/// a seek moves the player's clock to the requested time and reports success
/// (`completed == true`, zero drift) while the decoder keeps outputting from where
/// it was. Everything downstream — the progress bar, the highlighted lyric line,
/// the end-of-track check — then describes a position the audio never reached.
///
/// An `ipod-library://` URL is not a file either, so `FileManager.copyItem` cannot
/// be used; the audio has to be pulled through `AVURLAsset`, transcoded to a
/// container this app can play, and stored as an ordinary file. Seeking in that
/// file is exact, which is the whole point.
///
/// ## Disk
///
/// Exports are kept, not discarded on every song change, but the directory is
/// capped (`limitBytes`, 4 GB by default) and pruned least-recently-used first.
/// A 16 GB library therefore never costs 16 GB: only what has actually been played
/// is cached, and the oldest entries are dropped once the cap is reached.
actor MediaCacheService {
    static let shared = MediaCacheService()

    /// Default cap. Four gigabytes is roughly 120 four-minute FLAC→ALAC songs,
    /// which covers a listening history comfortably without a visible cost.
    static let defaultLimitBytes: Int64 = 4 * 1024 * 1024 * 1024

    /// The container the export produces.
    ///
    /// ALAC in an `.m4a` wrapper: lossless like the FLAC source, and a format
    /// `AVAssetExportSession` and `AVPlayer` both handle natively.
    private static let exportExtension = "m4a"

    private var inFlight: [UUID: Task<URL?, Never>] = [:]

    /// The configured cap, in bytes.
    ///
    /// Read from `UserDefaults` on demand rather than injected at start-up: the
    /// store is thread-safe and the value is only needed when pruning, so this
    /// avoids an ordering dependency between this actor and the settings object.
    private var limitBytes: Int64 {
        let gigabytes = UserDefaults.standard.double(
            forKey: SettingKey.mediaCacheLimitGB.rawValue
        )
        guard gigabytes > 0 else { return Self.defaultLimitBytes }
        return Int64(gigabytes * 1024 * 1024 * 1024)
    }

    /// Path this song's cached copy would occupy.
    func cachedURL(for songID: UUID) -> URL {
        AppDirectories.mediaCacheDirectory
            .appendingPathComponent(songID.uuidString)
            .appendingPathExtension(Self.exportExtension)
    }

    /// The cached copy, if it is already on disk.
    func existingURL(for songID: UUID) -> URL? {
        let url = cachedURL(for: songID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Any successful read counts as a use, so the LRU order reflects playback
        // rather than how long ago the file was written.
        touch(url)
        return url
    }

    /// Returns a playable local file for `song`, exporting it first if needed.
    ///
    /// Concurrent requests for the same song share one export, so tapping a song
    /// twice or prefetching it while it is being opened does not transcode twice.
    func localURL(
        for songID: UUID,
        assetURL: URL
    ) async -> URL? {
        if let existing = existingURL(for: songID) {
            return existing
        }
        if let task = inFlight[songID] {
            return await task.value
        }

        let destination = cachedURL(for: songID)
        let task = Task<URL?, Never> {
            await Self.export(assetURL: assetURL, to: destination)
        }
        inFlight[songID] = task
        let result = await task.value
        inFlight[songID] = nil
        if result != nil {
            await evictIfNeeded()
        }
        return result
    }

    /// Drops the least recently used files until the directory fits the cap.
    func evictIfNeeded() async {
        let directory = AppDirectories.mediaCacheDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ), !contents.isEmpty else {
            return
        }

        var entries: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        for url in contents {
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey]
            )
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((url, values?.contentModificationDate ?? .distantPast, size))
        }
        guard total > limitBytes else { return }

        // Oldest first: the files that have not been played in the longest time go
        // first, which is exactly the LRU order because `touch` updates the
        // modification date on every access.
        entries.sort { $0.date < $1.date }
        var removed = 0
        for entry in entries where total > limitBytes {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
            removed += 1
        }
        if removed > 0 {
            AppLog.log(
                "Media cache pruned \(removed) file(s); now \(total / 1_048_576) MB"
            )
        }
    }

    func clearAll() {
        let directory = AppDirectories.mediaCacheDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in contents {
            try? FileManager.default.removeItem(at: url)
        }
        AppLog.log("Media cache cleared")
    }

    func cachedSizeBytes() -> Int64 {
        let directory = AppDirectories.mediaCacheDirectory
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return contents.reduce(Int64(0)) { partial, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return partial + Int64(values?.fileSize ?? 0)
        }
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
    }

    // MARK: - Export

    /// Transcodes `assetURL` into an ALAC `.m4a` at `destination`.
    ///
    /// `AVAssetExportSession` is not used: its M4A preset encodes AAC, which is
    /// lossy, and its passthrough cannot write a FLAC source into a container this
    /// app can play. Reading decoded packets and re-encoding them as Apple
    /// Lossless keeps the audio bit-exact while producing a seekable file.
    private static func export(assetURL: URL, to destination: URL) async -> URL? {
        let asset = AVURLAsset(url: assetURL)
        do {
            // A protected or undownloaded item can be listed but not read; failing
            // here is expected and is reported rather than thrown at the user.
            guard try await asset.load(.isReadable),
                  !(try await asset.load(.hasProtectedContent)) else {
                AppLog.log("Media cache: item not readable or protected")
                return nil
            }
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                AppLog.log("Media cache: no audio track")
                return nil
            }
            let formats = try await track.load(.formatDescriptions)
            guard let format = formats.first else {
                AppLog.log("Media cache: no format description")
                return nil
            }
            let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
            let sampleRate = basic?.mSampleRate ?? 44_100
            let channels = max(1, Int(basic?.mChannelsPerFrame ?? 2))
            // CD-quality sources are handled as 16-bit integer PCM: half the data
            // of a 32-bit float conversion for the same result, and measurably
            // faster to pipe through the encoder. Higher-resolution sources keep
            // the float path so nothing is truncated.
            let sourceBits = Int(basic?.mBitsPerChannel ?? 16)
            let useFloat = sourceBits > 16

            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: destination)
            }

            let reader = try AVAssetReader(asset: asset)
            let pcmSettings: [String: Any] = useFloat
                ? [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false
                ]
                : [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            let readerOutput = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: pcmSettings
            )
            readerOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(readerOutput) else {
                AppLog.log("Media cache: reader rejected PCM output")
                return nil
            }
            reader.add(readerOutput)

            let writer = try AVAssetWriter(outputURL: destination, fileType: .m4a)
            let writerInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatAppleLossless,
                    AVEncoderBitDepthHintKey: max(16, min(24, sourceBits)),
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: channels
                ]
            )
            writerInput.expectsMediaDataInRealTime = false
            guard writer.canAdd(writerInput) else {
                AppLog.log("Media cache: writer rejected ALAC input")
                return nil
            }
            writer.add(writerInput)

            guard reader.startReading(), writer.startWriting() else {
                AppLog.log(
                    "Media cache: could not start (\(reader.error?.localizedDescription ?? "-") / "
                        + "\(writer.error?.localizedDescription ?? "-"))"
                )
                return nil
            }
            writer.startSession(atSourceTime: .zero)

            let queue = DispatchQueue(label: "sylara.mediaCache.export")
            // `requestMediaDataWhenReady` calls its block repeatedly until the
            // input is finished. The completion is resumed exactly once: the flag
            // is only touched on `queue`, where the block runs serially.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var didFinish = false
                writerInput.requestMediaDataWhenReady(on: queue) {
                    guard !didFinish else { return }
                    while writerInput.isReadyForMoreMediaData {
                        guard let buffer = readerOutput.copyNextSampleBuffer() else {
                            didFinish = true
                            writerInput.markAsFinished()
                            continuation.resume()
                            return
                        }
                        if !writerInput.append(buffer) {
                            reader.cancelReading()
                            didFinish = true
                            writerInput.markAsFinished()
                            continuation.resume()
                            return
                        }
                    }
                }
            }

            if reader.status == .failed {
                AppLog.log(
                    "Media cache: read failed \(reader.error?.localizedDescription ?? "-")"
                )
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
            // `finishWriting` has no async form on every supported SDK, so the
            // completion-handler variant is bridged explicitly.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting {
                    continuation.resume()
                }
            }
            guard writer.status == .completed else {
                AppLog.log(
                    "Media cache: write failed \(writer.error?.localizedDescription ?? "-")"
                )
                try? FileManager.default.removeItem(at: destination)
                return nil
            }

            let size = (try? FileManager.default
                .attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?
                .intValue ?? 0
            guard size > 1_024 else {
                AppLog.log("Media cache: output too small (\(size) bytes)")
                try? FileManager.default.removeItem(at: destination)
                return nil
            }
            AppLog.log(
                "Media cache: exported \(size / 1_048_576) MB at \(Int(sampleRate)) Hz / \(channels) ch"
            )
            return destination
        } catch {
            AppLog.log("Media cache: export threw \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }
}
