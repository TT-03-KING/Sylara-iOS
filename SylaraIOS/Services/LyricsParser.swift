import Foundation

enum LyricsParser {
    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let wordTimestampRegex = try! NSRegularExpression(
        pattern: #"<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>"#
    )
    private static let metadataRegex = try! NSRegularExpression(
        pattern: #"^\[([a-zA-Z]+):(.*?)\]$"#
    )

    private struct RawLine {
        var startTime: TimeInterval
        var text: String
        var words: [LyricWord]
        var sourceOrder: Int
        var isTranslation: Bool
    }

    private struct TimedSegment {
        var time: TimeInterval
        /// End of this segment, taken from the next timestamp on the same line.
        ///
        /// Keeping it here rather than inferring it later means a group made of
        /// several lines cannot stretch a word across its neighbour.
        var endTime: TimeInterval
        var text: String
    }

    private enum TextScript {
        case cjk
        case latin
        case cyrillic
        case kana
        case hangul
        case arabic
        case other
    }

    static func parse(_ source: String, duration: TimeInterval = 0) -> LyricsDocument {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var metadata: [String: String] = [:]
        var rawLines: [RawLine] = []
        var pendingUntimedLines: [String] = []
        var order = 0

        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let match = metadataRegex.firstMatch(in: line, range: line.fullNSRange),
               match.numberOfRanges == 3,
               let keyRange = Range(match.range(at: 1), in: line),
               let valueRange = Range(match.range(at: 2), in: line) {
                let key = String(line[keyRange]).lowercased()
                let value = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
                metadata[key] = value
                continue
            }

            let timestampMatches = timestampRegex.matches(in: line, range: line.fullNSRange)
            let content = timestampRegex.stringByReplacingMatches(
                in: line,
                range: line.fullNSRange,
                withTemplate: ""
            ).trimmingCharacters(in: .whitespaces)

            if timestampMatches.isEmpty {
                let isTranslation = isTranslationLine(content)
                let cleaned = cleanText(content)
                if !cleaned.isEmpty {
                    if let last = rawLines.last {
                        rawLines.append(
                            RawLine(
                                startTime: last.startTime,
                                text: cleaned,
                                words: [],
                                sourceOrder: order,
                                isTranslation: isTranslation
                            )
                        )
                        order += 1
                    } else {
                        pendingUntimedLines.append(cleaned)
                    }
                }
                continue
            }

            let isTranslation = isTranslationLine(content)
            let text: String
            let words: [LyricWord]
            if timestampMatches.count >= 2 {
                // Karaoke style LRC: several timestamps on a single line, one per
                // syllable or word, for example `[00:12.00]你[00:12.50]好`.
                let segments = timedSegments(from: timestampMatches, in: line)
                let segmentWords = segments
                    .filter { !$0.text.isEmpty }
                    .map { segment in
                        LyricWord(
                            startTime: segment.time,
                            // Real end from the next timestamp, so a word never
                            // runs on into the next line's timing.
                            endTime: max(segment.time + 0.05, segment.endTime),
                            text: segment.text
                        )
                    }
                let joined = segmentWords.map(\.text).joined()
                let cleaned = cleanText(joined)
                if cleaned.isEmpty, segmentWords.isEmpty {
                    continue
                }
                text = cleaned
                words = cleaned == joined ? segmentWords : []
            } else {
                let wordResult = parseWordTimings(from: content)
                text = cleanText(wordResult.text)
                words = wordResult.words
            }
            guard !text.isEmpty || !words.isEmpty else { continue }
            let rawStartIndex = rawLines.count
            if let timestampMatch = timestampMatches.first,
               let time = timestampValue(from: timestampMatch, in: line) {
                rawLines.append(
                    RawLine(
                        startTime: time,
                        text: text,
                        words: words,
                        sourceOrder: order,
                        isTranslation: isTranslation
                    )
                )
                order += 1
            }

            if rawStartIndex == 0, !pendingUntimedLines.isEmpty {
                let attached = pendingUntimedLines.joined(separator: " ")
                pendingUntimedLines.removeAll()
                for index in rawStartIndex..<rawLines.count {
                    rawLines.append(
                        RawLine(
                            startTime: rawLines[index].startTime,
                            text: attached,
                            words: [],
                            sourceOrder: order,
                            isTranslation: rawLines[index].isTranslation
                        )
                    )
                    order += 1
                }
            }
        }

        if rawLines.isEmpty, !pendingUntimedLines.isEmpty {
            let spacing = duration > 0
                ? max(0.4, duration / Double(pendingUntimedLines.count))
                : 2.8
            for (index, text) in pendingUntimedLines.enumerated() {
                rawLines.append(
                    RawLine(
                        startTime: Double(index) * spacing,
                        text: text,
                        words: [],
                        sourceOrder: index,
                        isTranslation: false
                    )
                )
            }
        }

        let offset = TimeInterval(metadata["offset"] ?? "0").map { $0 / 1000 } ?? 0
        if offset != 0 {
            for index in rawLines.indices {
                rawLines[index].startTime = max(0, rawLines[index].startTime + offset)
            }
        }

        let documentScript = dominantScript(in: rawLines.map(\.text).joined(separator: " "))
        let groups = groupedLines(rawLines)
        var lines: [LyricLine] = []

        for (index, group) in groups.enumerated() {
            let sorted = group.sorted { lhs, rhs in
                if abs(lhs.startTime - rhs.startTime) > 0.001 {
                    return lhs.startTime < rhs.startTime
                }
                return lhs.sourceOrder < rhs.sourceOrder
            }
            guard let startTime = sorted.first?.startTime else { continue }

            let uniqueTexts = deduplicatedTexts(sorted.map(\.text))
            guard !uniqueTexts.isEmpty else { continue }

            let sourcePrimary = sorted
                .filter { !$0.isTranslation }
                .min { $0.sourceOrder < $1.sourceOrder }?
                .text
                ?? sorted.min { $0.sourceOrder < $1.sourceOrder }?.text
            let primaryIndex = sourcePrimary
                .flatMap { uniqueTexts.firstIndex(of: $0) }
                ?? primaryTextIndex(
                    in: uniqueTexts,
                    dominantScript: documentScript
                )
            let primaryText = uniqueTexts[primaryIndex]
            let explicitTranslationTexts = deduplicatedTexts(
                sorted.filter(\.isTranslation).map(\.text)
            ).filter { $0 != primaryText }
            let translationTexts = explicitTranslationTexts.isEmpty
                ? uniqueTexts.enumerated()
                    .filter { $0.offset != primaryIndex }
                    .map(\.element)
                : explicitTranslationTexts
            let translation = translationTexts.isEmpty ? nil : translationTexts.joined(separator: "\n")

            let nextStart = index + 1 < groups.count
                ? groups[index + 1].map(\.startTime).min() ?? (startTime + 5)
                : startTime + estimatedDuration(for: primaryText)
            let rawPrimary = sorted.first { $0.text == primaryText } ?? sorted[0]
            var words = completeWordTimings(
                rawPrimary.words,
                fallbackStart: startTime,
                fallbackEnd: nextStart,
                fullText: primaryText
            )
            if words.isEmpty,
               let timingDonor = sorted.first(where: { !$0.words.isEmpty }) {
                words = distributeWordTimings(
                    text: primaryText,
                    donorWords: timingDonor.words,
                    fallbackStart: startTime,
                    fallbackEnd: nextStart
                )
            }
            if words.isEmpty {
                words = generatedWordTimings(
                    text: primaryText,
                    startTime: startTime,
                    endTime: nextStart
                )
            }

            lines.append(
                LyricLine(
                    startTime: startTime,
                    endTime: max(startTime + 0.2, nextStart),
                    text: primaryText,
                    translation: translation,
                    words: words,
                    sourceOrder: rawPrimary.sourceOrder
                )
            )
        }

        lines.sort {
            if abs($0.startTime - $1.startTime) > 0.001 {
                return $0.startTime < $1.startTime
            }
            return $0.sourceOrder < $1.sourceOrder
        }

        return LyricsDocument(metadata: metadata, lines: lines)
    }

    /// Whether a parsed line carries timing that came from the file rather than
    /// from this parser's estimate.
    ///
    /// `generatedWordTimings` spreads a line's duration evenly over its
    /// characters, which is a guess: it looks like karaoke but never matches the
    /// singing. Those lines are kept for word-level fallback, but they are not
    /// treated as "word timed" for the purpose of showing a karaoke highlight.
    static func hasExplicitWordTiming(_ line: LyricLine) -> Bool {
        line.words.count > 1 && line.words.contains { word in
            word.startTime > line.startTime + 0.001
        }
    }

    /// Replaces a line's words with the explicit timings of the matching line in
    /// the timed copy, keeping everything else from `lines`.
    ///
    /// Matching is by text *and* by time. Text alone is not enough: a chorus
    /// repeats word for word, so the third repetition would be handed the timing
    /// of the first one. Both copies describe the same recording, so the right
    /// counterpart is the one with the same text whose start is closest in time —
    /// unlike matching by line number, this survives a copy that carries extra or
    /// missing lines (credits, blank pauses).
    static func adoptingWordTimings(
        from timedDocument: LyricsDocument,
        into lines: [LyricLine]
    ) -> [LyricLine] {
        let timed = timedDocument.lines.filter { hasExplicitWordTiming($0) }
        guard !timed.isEmpty, !lines.isEmpty else { return lines }

        struct Candidate {
            var index: Int
            var key: String
            var startTime: TimeInterval
            var isClaimed = false
        }
        var candidates = timed.enumerated().map { index, line in
            Candidate(index: index, key: normalizedKey(line.text), startTime: line.startTime)
        }
        /// How far apart two copies of the same lyric may start and still be the
        /// same sung line. Translations or a user offset stay well inside this.
        let tolerance: TimeInterval = 1.5

        return lines.map { line in
            let key = normalizedKey(line.text)
            guard !key.isEmpty else { return line }

            var best: Int?
            var bestDistance = TimeInterval.greatestFiniteMagnitude
            for candidateIndex in candidates.indices
            where candidates[candidateIndex].key == key && !candidates[candidateIndex].isClaimed {
                let distance = abs(candidates[candidateIndex].startTime - line.startTime)
                if distance < bestDistance {
                    bestDistance = distance
                    best = candidateIndex
                }
            }
            guard let candidateIndex = best,
                  bestDistance <= tolerance else {
                return line
            }
            // Each timed line is handed out once, so a repeated lyric takes its
            // own occurrence rather than sharing the first one's timing.
            candidates[candidateIndex].isClaimed = true
            var updated = line
            updated.words = timed[candidates[candidateIndex].index].words
            return updated
        }
    }

    private static func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { !$0.isWhitespace }
    }

    /// Groups raw lines that describe the same sung line.
    ///
    /// A group is normally a line plus its translation, which share a timestamp
    /// to within a few milliseconds. Two lines with the *same* text are never
    /// merged, however close their timestamps: karaoke exports routinely start the
    /// next line on the exact instant the previous one ends (the last word of line
    /// N and the first word of line N+1 both carry that timestamp), and merging
    /// them produced a single line whose text was two lines run together with one
    /// line's worth of word timing.
    private static func groupedLines(_ rawLines: [RawLine]) -> [[RawLine]] {
        let sorted = rawLines.sorted {
            if abs($0.startTime - $1.startTime) > 0.001 {
                return $0.startTime < $1.startTime
            }
            return $0.sourceOrder < $1.sourceOrder
        }

        var groups: [[RawLine]] = []
        for line in sorted {
            if let last = groups.last,
               let anchor = last.first,
               abs(anchor.startTime - line.startTime) <= 0.12,
               last.allSatisfy({ normalizedKey($0.text) != normalizedKey(line.text) }) {
                groups[groups.count - 1].append(line)
            } else {
                groups.append([line])
            }
        }
        return groups
    }

    private static func primaryTextIndex(in texts: [String], dominantScript: TextScript) -> Int {
        guard texts.count > 1 else { return 0 }

        let scores = texts.map { scriptScore(in: $0, target: dominantScript) }
        if let best = scores.indices.max(by: { scores[$0] < scores[$1] }),
           scores[best] > 0,
           scores[best] != scores[0] {
            return best
        }

        return 0
    }

    private static func dominantScript(in text: String) -> TextScript {
        var scores: [TextScript: Int] = [:]
        for scalar in text.unicodeScalars {
            let script = textScript(for: scalar)
            guard script != .other else { continue }
            scores[script, default: 0] += 1
        }
        return scores.max(by: { $0.value < $1.value })?.key ?? .latin
    }

    private static func scriptScore(in text: String, target: TextScript) -> Int {
        text.unicodeScalars.reduce(into: 0) { result, scalar in
            if textScript(for: scalar) == target {
                result += 1
            }
        }
    }

    private static func textScript(for scalar: UnicodeScalar) -> TextScript {
        let value = scalar.value
        switch value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return .cjk
        case 0x3040...0x30FF:
            return .kana
        case 0xAC00...0xD7AF:
            return .hangul
        case 0x0400...0x052F:
            return .cyrillic
        case 0x0600...0x06FF, 0x0750...0x077F:
            return .arabic
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F:
            return .latin
        default:
            return .other
        }
    }

    private static func deduplicatedTexts(_ texts: [String]) -> [String] {
        var seen = Set<String>()
        return texts.filter { text in
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    private static func parseWordTimings(from content: String) -> (text: String, words: [LyricWord]) {
        let matches = wordTimestampRegex.matches(in: content, range: content.fullNSRange)
        guard !matches.isEmpty else {
            return (content, [])
        }

        var words: [LyricWord] = []
        for index in matches.indices {
            let match = matches[index]
            guard let start = timestampValue(from: match, in: content) else { continue }
            let textStart = match.range.upperBound
            let textEnd = index + 1 < matches.count ? matches[index + 1].range.location : content.utf16.count
            guard textStart < textEnd,
                  let range = Range(NSRange(location: textStart, length: textEnd - textStart), in: content) else {
                continue
            }
            let wordText = String(content[range])
            if !wordText.isEmpty {
                words.append(LyricWord(startTime: start, endTime: start, text: wordText))
            }
        }

        let plain = wordTimestampRegex.stringByReplacingMatches(
            in: content,
            range: content.fullNSRange,
            withTemplate: ""
        )
        return (plain, words)
    }

    private static func timedSegments(
        from matches: [NSTextCheckingResult],
        in line: String
    ) -> [TimedSegment] {
        var segments: [TimedSegment] = []
        for index in matches.indices {
            let match = matches[index]
            let textStart = match.range.upperBound
            let textEnd = index + 1 < matches.count
                ? matches[index + 1].range.location
                : line.utf16.count
            guard let time = timestampValue(from: match, in: line),
                  textEnd > textStart,
                  let range = Range(
                    NSRange(location: textStart, length: textEnd - textStart),
                    in: line
                  ) else {
                continue
            }
            let text = String(line[range])
            guard !text.isEmpty else { continue }
            // A segment runs until the next timestamp on this same line. The last
            // one has no successor, so it is left open and closed against the
            // line's own end by `completeWordTimings`.
            let endTime = index + 1 < matches.count
                ? timestampValue(from: matches[index + 1], in: line) ?? time
                : time
            segments.append(
                TimedSegment(
                    time: time,
                    endTime: max(time, endTime),
                    text: text
                )
            )
        }
        return segments
    }

    private static func completeWordTimings(
        _ words: [LyricWord],
        fallbackStart: TimeInterval,
        fallbackEnd: TimeInterval,
        fullText: String
    ) -> [LyricWord] {
        guard !words.isEmpty else { return [] }

        var completed = words.sorted { $0.startTime < $1.startTime }
        for index in completed.indices {
            // A karaoke LRC stamps both ends of every segment, so the end that
            // came with the file is kept when it is sane. Falling back to the next
            // word's start is only right for files that stamp starts alone.
            let hasOwnEnd = completed[index].endTime > completed[index].startTime + 0.001
            let end: TimeInterval
            if hasOwnEnd {
                end = completed[index].endTime
            } else if index + 1 < completed.count {
                end = completed[index + 1].startTime
            } else {
                end = fallbackEnd
            }
            completed[index].endTime = max(completed[index].startTime + 0.05, end)
        }

        let joined = completed.map(\.text).joined()
        if joined != fullText, !fullText.isEmpty {
            return [
                LyricWord(
                    startTime: fallbackStart,
                    endTime: fallbackEnd,
                    text: fullText
                )
            ]
        }
        return completed
    }

    private static func distributeWordTimings(
        text: String,
        donorWords: [LyricWord],
        fallbackStart: TimeInterval,
        fallbackEnd: TimeInterval
    ) -> [LyricWord] {
        let tokens = timingTokens(for: text)
        guard !tokens.isEmpty, !donorWords.isEmpty else { return [] }

        let donorStart = donorWords.map(\.startTime).min() ?? fallbackStart
        let donorEnd = donorWords.map(\.endTime).max() ?? fallbackEnd
        let timelineStart = max(fallbackStart, donorStart)
        let timelineEnd = max(timelineStart + 0.2, min(fallbackEnd, donorEnd))
        let totalWeight = max(1, tokens.reduce(0) { $0 + max(1, $1.count) })
        var cursor = timelineStart
        var result: [LyricWord] = []

        for token in tokens {
            let weight = Double(max(1, token.count)) / Double(totalWeight)
            let end = min(timelineEnd, cursor + (timelineEnd - timelineStart) * weight)
            result.append(
                LyricWord(
                    startTime: cursor,
                    endTime: max(cursor + 0.04, end),
                    text: token
                )
            )
            cursor = end
        }

        if !result.isEmpty {
            result[result.count - 1].endTime = timelineEnd
        }
        return result
    }

    private static func generatedWordTimings(
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> [LyricWord] {
        let tokens = timingTokens(for: text)
        guard tokens.count > 1 else { return [] }

        let duration = max(0.2, endTime - startTime)
        let totalWeight = max(1, tokens.reduce(0) { $0 + max(1, $1.count) })
        var cursor = startTime
        var result: [LyricWord] = []

        for token in tokens {
            let ratio = Double(max(1, token.count)) / Double(totalWeight)
            let next = min(endTime, cursor + duration * ratio)
            result.append(
                LyricWord(
                    startTime: cursor,
                    endTime: max(cursor + 0.04, next),
                    text: token
                )
            )
            cursor = next
        }
        if !result.isEmpty {
            result[result.count - 1].endTime = endTime
        }
        return result
    }

    private static func timingTokens(for text: String) -> [String] {
        if text.contains(where: { $0.isWhitespace }) {
            return text.split(separator: " ", omittingEmptySubsequences: true).map { "\($0) " }
        }
        return text.map { String($0) }
    }

    private static func cleanText(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "【翻译】", "[翻译]", "翻译：", "翻译:", "译文：", "译文:",
            "[translation]", "translation:", "translation："
        ]
        for prefix in prefixes where result.lowercased().hasPrefix(prefix.lowercased()) {
            result = String(result.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }

        if result.hasPrefix("//") {
            result = String(result.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    private static func isTranslationLine(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.hasPrefix("//")
            || value.hasPrefix("【翻译】")
            || value.hasPrefix("[翻译]")
            || value.hasPrefix("翻译：")
            || value.hasPrefix("翻译:")
            || value.hasPrefix("译文：")
            || value.hasPrefix("译文:")
            || value.hasPrefix("[translation]")
            || value.hasPrefix("translation:")
            || value.hasPrefix("translation：")
    }

    private static func estimatedDuration(for text: String) -> TimeInterval {
        max(2.4, min(9, Double(text.count) * 0.22))
    }

    private static func timestampValue(
        from match: NSTextCheckingResult,
        in source: String
    ) -> TimeInterval? {
        guard match.numberOfRanges >= 3,
              let minuteRange = Range(match.range(at: 1), in: source),
              let secondRange = Range(match.range(at: 2), in: source),
              let minutes = Double(source[minuteRange]),
              let seconds = Double(source[secondRange]) else {
            return nil
        }

        var fraction = 0.0
        if match.numberOfRanges >= 4, match.range(at: 3).location != NSNotFound,
           let fractionRange = Range(match.range(at: 3), in: source) {
            let raw = String(source[fractionRange])
            fraction = (Double(raw) ?? 0) / pow(10, Double(raw.count))
        }
        return minutes * 60 + seconds + fraction
    }
}

private extension String {
    var fullNSRange: NSRange {
        NSRange(startIndex..<endIndex, in: self)
    }
}
