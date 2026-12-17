import AVFoundation
import Foundation

/// 本地音频的轻量分析：RMS 包络、开头静音长度、粗略 BPM。
///
/// 只读本地文件（在线流不下载分析）；分析失败返回 nil，规划器会回退固定淡化。
actor AutoMixAnalyzer {
    static let shared = AutoMixAnalyzer()

    private var cache: [UUID: AutoMixAnalysis] = [:]

    func analysis(for songID: UUID, url: URL) async -> AutoMixAnalysis? {
        if let cached = cache[songID] { return cached }
        let result = await Task.detached(priority: .utility) {
            Self.analyze(url: url)
        }.value
        if let result { cache[songID] = result }
        return result
    }

    func removeAll() {
        cache.removeAll()
    }

    private static func analyze(url: URL) -> AutoMixAnalysis? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0 else { return nil }
        let windowFrames = AVAudioFrameCount(sampleRate * 0.1)
        guard windowFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames) else {
            return nil
        }
        let totalFrames = file.length
        var energies: [Double] = []
        let maxWindows = Int(60.0 / 0.1) // 只分析前 60 秒；开头与 BPM 足够
        while file.framePosition < totalFrames, energies.count < maxWindows {
            do {
                try file.read(into: buffer, frameCount: windowFrames)
            } catch {
                break
            }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            guard let data = buffer.floatChannelData else { break }
            let channelCount = Int(format.channelCount)
            var sum: Double = 0
            for channel in 0..<channelCount {
                let samples = data[channel]
                for index in 0..<frames {
                    let value = Double(samples[index])
                    sum += value * value
                }
            }
            let count = max(1, frames * channelCount)
            energies.append((sum / Double(count)).squareRoot())
        }
        guard !energies.isEmpty else { return nil }

        // 粗略 BPM：对能量差分（起音）做自相关，滞后 0.3–1.0 秒。
        var onsets = [Double](repeating: 0, count: energies.count)
        for index in 1..<energies.count {
            onsets[index] = max(0, energies[index] - energies[index - 1])
        }
        var bestLag = 0
        var bestScore = 0.0
        if onsets.count > 7 {
            for lag in 3...min(10, onsets.count - 1) {
                var score = 0.0
                for index in 0..<(onsets.count - lag) {
                    score += onsets[index] * onsets[index + lag]
                }
                if score > bestScore {
                    bestScore = score
                    bestLag = lag
                }
            }
        }
        let bpm = bestLag > 0 ? 60.0 / (Double(bestLag) * 0.1) : nil

        // 开头静音：连续低于约 -34 dB 的窗口，最多算 20 秒。
        let threshold = 0.02
        var quietWindows = 0
        for energy in energies.prefix(200) {
            if energy < threshold {
                quietWindows += 1
            } else {
                break
            }
        }
        let quietOpening = min(20, Double(quietWindows) * 0.1)

        return AutoMixAnalysis(
            duration: Double(totalFrames) / sampleRate,
            bpm: bpm,
            quietOpening: quietOpening,
            windowCount: energies.count
        )
    }
}
