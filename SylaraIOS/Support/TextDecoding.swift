import CoreFoundation
import Foundation

/// Robust text decoding helpers for tags and lyrics.
///
/// Audio files in the wild mix UTF-8, UTF-16 and legacy Chinese encodings, and
/// they are often written with a wrong or missing encoding marker. Decoding
/// blindly with the declared encoding silently produces mojibake, so every
/// candidate reading is scored and the most plausible one wins.
///
/// Legacy Chinese is the tricky part: GBK bytes read as Big5 (and the other way
/// round) still produce valid looking ideographs, for example the GBK bytes of
/// "暗香" read as Big5 become "做眅". Choosing between the two therefore uses a
/// structural signal, the share of characters that land inside the encoding's
/// frequently used character blocks, instead of raw character statistics.
enum TextDecoding {
    static let gb18030: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )

    static let big5: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)
        )
    )

    /// Windows-1252, written as its raw `kCFStringEncodingWindowsLatin1` value
    /// (0x0500) because the `CFStringEncodings` case for it is not available in
    /// every SDK.
    static let windowsLatin1: String.Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x0500))
    )

    /// A possible reading of a byte payload together with how plausible it is.
    struct Reading {
        var text: String
        var quality: Double
        var label: String
    }

    // MARK: - Public helpers

    /// Decodes raw bytes by trying every plausible reading and keeping the most
    /// plausible one.
    static func decode(_ data: Data) -> String? {
        guard let best = bestReading(of: data) else { return nil }
        return best.text
    }

    /// Chooses the most plausible value for a metadata field, from the string
    /// the system decoded and the raw tag bytes, whichever is trustworthy, and
    /// reports how confident that reading is.
    static func bestField(stringValue: String?, data: Data?) -> Reading? {
        if let data, !data.isEmpty, let top = bestReading(of: data) {
            // A confident reading of the bytes always beats the system string,
            // which may have been decoded with the wrong charset.
            if top.quality >= 0.7 {
                return top
            }
            if let value = stringValue, !value.isEmpty {
                let cleaned = normalize(repaired(value))
                if !cleaned.isEmpty, score(cleaned) > score(top.text) + 0.05 {
                    return Reading(
                        text: cleaned,
                        quality: min(top.quality, 0.95),
                        label: "string"
                    )
                }
                return top
            }
            return top
        }
        guard let value = stringValue, !value.isEmpty else { return nil }
        let cleaned = normalize(repaired(value))
        guard !cleaned.isEmpty else { return nil }
        return Reading(text: cleaned, quality: tableQuality(cleaned), label: "string")
    }

    /// Same as `decode`, but prefers an existing value unless a clearly better
    /// reading of the same bytes exists. Used to repair tags the system decoded
    /// with the wrong encoding.
    static func refined(_ data: Data, current: String?) -> String? {
        guard let best = bestReading(of: data) else { return current }
        let cleanedCurrent = current.map(normalize)
        guard let cleanedCurrent, !cleanedCurrent.isEmpty else { return best.text }
        if normalize(best.text) == cleanedCurrent { return current }

        let readings = readings(of: data)
        if let currentReading = readings.first(where: { normalize($0.text) == cleanedCurrent }) {
            // The stored value is one of the possible readings of these bytes,
            // so a clearly better reading is a wrong-encoding fix. Trustworthy
            // readings (valid UTF-8, clean GBK/Big5, clean UTF-16) top out at
            // 1.0, so a correct value can never be replaced by this rule.
            return best.quality > currentReading.quality + 0.15 ? best.text : current
        }

        // The stored value does not come from these bytes (another tag version,
        // a truncated tag, or an edited value), so leave it untouched.
        return current
    }

    /// All readings of a payload, most plausible first.
    static func readings(of data: Data) -> [Reading] {
        var payload = data
        if let first = payload.first, first <= 3, payload.count > 1 {
            payload.removeFirst()
        }
        guard !payload.isEmpty else { return [] }

        var readings: [Reading] = []

        if let raw = String(data: payload, encoding: .utf8),
           !raw.contains("\u{FFFD}") {
            let text = normalize(raw)
            if !text.isEmpty {
                readings.append(
                    Reading(text: text, quality: utf8Quality(text), label: "utf8")
                )
            }
        }

        if let reading = legacyReading(
            of: payload,
            encoding: gb18030,
            label: "gb18030",
            rate: gbCommonRating
        ) {
            readings.append(reading)
        }

        if let reading = legacyReading(
            of: payload,
            encoding: big5,
            label: "big5",
            rate: big5CommonRating
        ) {
            readings.append(reading)
        }

        for encoding in [
            String.Encoding.utf16,
            .utf16LittleEndian,
            .utf16BigEndian
        ] {
            guard let raw = String(data: payload, encoding: encoding),
                  !raw.contains("\u{FFFD}") else {
                continue
            }
            let text = normalize(raw)
            if !text.isEmpty {
                readings.append(
                    Reading(text: text, quality: tableQuality(text) * 0.95, label: "utf16")
                )
            }
        }

        if let raw = String(data: payload, encoding: windowsLatin1) {
            let text = normalize(raw)
            if !text.isEmpty {
                readings.append(
                    Reading(text: text, quality: tableQuality(text) * 0.9, label: "latin1")
                )
            }
        }

        // Deterministic ordering: keep the preference order above for close
        // calls, so a GBK payload never loses to Big5 by a rounding hair.
        return readings
            .enumerated()
            .sorted { lhs, rhs in
                if abs(lhs.element.quality - rhs.element.quality) > 0.02 {
                    return lhs.element.quality > rhs.element.quality
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    static func bestReading(of data: Data) -> Reading? {
        readings(of: data).first
    }

    /// Repairs text that was decoded with the wrong encoding after the fact.
    /// Handles UTF-8 read as Latin-1/GBK, legacy Chinese read as Latin-1 and
    /// UTF-16 bytes read as Latin-1.
    static func repaired(_ text: String) -> String {
        let cleaned = normalize(text)
        guard !cleaned.isEmpty else { return cleaned }
        guard !cleaned.unicodeScalars.allSatisfy(\.isASCII) else { return cleaned }

        var candidates = [cleaned]
        let garbled = looksGarbled(cleaned)

        // UTF-8 bytes read as a legacy Chinese encoding: recover them.
        if containsCJK(cleaned), garbled || containsRareCJK(cleaned) {
            appendBridged(
                from: cleaned,
                bridges: [gb18030, big5],
                targets: [.utf8],
                into: &candidates
            )
        }

        if garbled {
            appendBridged(
                from: cleaned,
                bridges: [windowsLatin1, .isoLatin1],
                targets: [.utf8, gb18030, big5, .utf16LittleEndian, .utf16BigEndian],
                into: &candidates
            )
        }

        guard let best = best(of: candidates, minimumImprovement: 0.3) else { return cleaned }
        return best
    }

    /// True when the text contains replacement characters or the telltale
    /// Latin-1/GBK mojibake sequences produced by mis-decoded UTF-8 bytes.
    static func looksGarbled(_ text: String) -> Bool {
        garbledRatio(text) >= 0.28
    }

    /// Stricter variant used to reject lyrics that stayed garbled after every
    /// repair attempt.
    static func looksLikeMojibake(_ text: String) -> Bool {
        garbledRatio(text) >= 0.45
    }

    static func containsReplacementCharacter(_ text: String) -> Bool {
        text.contains("\u{FFFD}")
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { isCJK($0.value) }
    }

    /// True when a CJK character is unlikely to appear in real text, which is
    /// what a wrong charset conversion usually produces.
    static func containsRareCJK(_ text: String) -> Bool {
        text.contains { character in
            guard let scalar = character.unicodeScalars.first,
                  isCJK(scalar.value) else {
                return false
            }
            return !commonCJKCharacters.contains(character)
        }
    }

    static func garbledRatio(_ text: String) -> Double {
        guard !text.isEmpty else { return 0 }
        if text.contains("\u{FFFD}") { return 1 }
        var suspicious = 0
        var total = 0

        for scalar in text.unicodeScalars {
            let value = scalar.value
            guard !CharacterSet.whitespacesAndNewlines.contains(scalar),
                  !CharacterSet.decimalDigits.contains(scalar) else {
                continue
            }
            total += 1
            if value >= 0x80, value <= 0xFF {
                suspicious += 1
            }
        }

        guard total > 0, suspicious > 0 else { return 0 }

        let cjkCount = text.unicodeScalars.reduce(into: 0) { result, scalar in
            if isCJK(scalar.value) { result += 1 }
        }
        if cjkCount > 0, suspicious < total / 2 { return 0 }
        return Double(suspicious) / Double(total)
    }

    /// Heuristic plausibility of already decoded text; higher is better. Text
    /// made of frequent characters scores highest, mojibake scores near zero.
    static func score(_ text: String) -> Double {
        guard !text.isEmpty else { return -.infinity }
        var score = 0.0
        var total = 0

        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x09, 0x0A, 0x0D:
                score += 0.1
            case 0x20:
                score += 0.2
            case 0x21...0x7E:
                score += 0.95
            case 0x3000...0x303F, 0xFF01...0xFF60:
                score += 1.4
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                score += commonCJKCharacters.contains(Character(scalar)) ? 1.6 : 0.45
            case 0x3040...0x30FF, 0xAC00...0xD7AF:
                score += 1.5
            case 0x0400...0x052F, 0x0600...0x06FF:
                score += 1.2
            case 0x00C0...0x024F:
                score += 0.8
            case 0x0080...0x00BF:
                score -= 1.6
            case 0x2028, 0x2029:
                score -= 0.6
            case 0xFFFD:
                score -= 4.0
            case 0x0100...0x2FFF, 0xE000...0xF8FF:
                score -= 0.9
            default:
                score -= 0.5
            }
            total += 1
        }

        guard total > 0 else { return -.infinity }
        return score / Double(total)
    }

    /// Returns the highest scoring candidate, keeping the first one when the
    /// difference is not meaningful so that correct text is never degraded.
    static func best(
        of candidates: [String],
        minimumImprovement: Double = 0.02
    ) -> String? {
        guard let first = candidates.first else { return nil }
        var bestText = first
        var bestScore = score(first)

        for candidate in candidates.dropFirst() {
            let candidateScore = score(candidate)
            if candidateScore > bestScore + minimumImprovement {
                bestText = candidate
                bestScore = candidateScore
            }
        }
        return bestText
    }

    // MARK: - Reading builders

    private static func utf8Quality(_ text: String) -> Double {
        var cjk = 0
        var ascii = 0
        var other = 0
        for scalar in text.unicodeScalars {
            if isCJK(scalar.value) {
                cjk += 1
            } else if scalar.isASCII {
                ascii += 1
            } else {
                other += 1
            }
        }
        let total = cjk + ascii + other
        guard total > 0 else { return 0 }
        if cjk == 0, other == 0 { return 0.7 }
        return min(1.0, 0.75 + Double(cjk + other) / Double(total) * 0.25)
    }

    private static func tableQuality(_ text: String) -> Double {
        let raw = score(text)
        guard raw.isFinite else { return 0 }
        return min(1, max(0, (raw + 0.3) / 1.9))
    }

    private static func legacyReading(
        of data: Data,
        encoding: String.Encoding,
        label: String,
        rate: (UInt8, UInt8) -> Double
    ) -> Reading? {
        guard let quality = structuralQuality(of: data, rate: rate) else { return nil }
        guard let raw = String(data: data, encoding: encoding),
              !raw.contains("\u{FFFD}") else {
            return nil
        }
        let text = normalize(raw)
        guard !text.isEmpty else { return nil }
        return Reading(text: text, quality: quality, label: label)
    }

    /// Walks the bytes and rates how much of the payload falls into the
    /// frequently used character blocks of the encoding. Returns nil when the
    /// byte stream is not valid for that encoding.
    private static func structuralQuality(
        of data: Data,
        rate: (UInt8, UInt8) -> Double
    ) -> Double? {
        let bytes = [UInt8](data)
        var index = 0
        var score = 0.0
        var total = 0.0

        while index < bytes.count {
            let first = bytes[index]
            if first < 0x80 {
                index += 1
                total += 1
                score += asciiRating(first)
                continue
            }
            if index + 1 < bytes.count {
                let second = bytes[index + 1]
                if first >= 0x81, first <= 0xFE,
                   second >= 0x40, second <= 0xFE, second != 0x7F {
                    total += 1
                    score += rate(first, second)
                    index += 2
                    continue
                }
            }
            if index + 3 < bytes.count {
                let second = bytes[index + 1]
                let third = bytes[index + 2]
                let fourth = bytes[index + 3]
                if first >= 0x81, first <= 0xFE,
                   second >= 0x30, second <= 0x39,
                   third >= 0x81, third <= 0xFE,
                   fourth >= 0x30, fourth <= 0x39 {
                    total += 1
                    score += 0.35
                    index += 4
                    continue
                }
            }
            return nil
        }

        guard total > 0 else { return nil }
        return score / total
    }

    private static func asciiRating(_ byte: UInt8) -> Double {
        switch byte {
        case 0x20, 0x2D, 0x2E, 0x2F, 0x28, 0x29, 0x2C:
            return 0.6
        case 0x21...0x7E:
            return 0.65
        default:
            return 0.05
        }
    }

    /// GB2312 level one (the 3755 most frequent characters) is the strongest
    /// signal that a GBK byte pair is real text rather than a wrong reading.
    private static func gbCommonRating(first: UInt8, second: UInt8) -> Double {
        if second < 0xA1 { return 0.15 }
        if first >= 0xB0, first <= 0xD7 { return 1.0 }
        if first >= 0xD8, first <= 0xF7 { return 0.5 }
        if first >= 0xA1, first <= 0xA9 { return 0.35 }
        return 0.15
    }

    /// Big5 keeps its frequently used characters in dedicated code ranges.
    private static func big5CommonRating(first: UInt8, second: UInt8) -> Double {
        let code = Int(first) << 8 | Int(second)
        if code >= 0xA440, code <= 0xC67E { return 1.0 }
        if code >= 0xC940, code <= 0xF9D5 { return 0.5 }
        if code >= 0xC67F, code <= 0xC93F { return 0.2 }
        return 0.15
    }

    private static func appendBridged(
        from text: String,
        bridges: [String.Encoding],
        targets: [String.Encoding],
        into candidates: inout [String]
    ) {
        for bridge in bridges {
            guard let bytes = text.data(using: bridge) else { continue }
            for target in targets where target != bridge {
                guard let value = String(data: bytes, encoding: target),
                      !value.isEmpty,
                      !value.contains("\u{FFFD}") else {
                    continue
                }
                let cleaned = normalize(value)
                if !cleaned.isEmpty {
                    candidates.append(cleaned)
                }
            }
        }
    }

    private static func normalize(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{0000}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCJK(_ value: UInt32) -> Bool {
        (0x3400...0x4DBF).contains(value)
            || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value)
    }

    /// Frequent simplified Chinese characters. Lyrics and titles are made of
    /// these; the ideographs produced by mis-decoding UTF-8 bytes as GB18030
    /// are not.
    private static let commonCJKCharacters: Set<Character> = Set(
        Array(
            "的一是了我不人在他有这为之大来以个中上们到说国和地也子时道出而要于就下得可你年生自会那后能对着事其里所去行过家十用发天如然作方成者多日都三二无同么经法当起与好看学进种将还分此心前面又定见只主没公从问很最重并手应战向头文体政美相见被利什等产或新己制身果加西斯月话合回特代内信表化老给世位次度门任常先海通教儿原东声提立及比员解水名真论处走义各入几口认条平系气题活更别打女变四神总何电数安少报才结反受目太量再感建务做接必场件计管期市直德资命山金指克许统区保至队形社便空决治展马科司五基眼书非则听白却界达光放强即像难且权思王象完设式色路记南品住告类求据程北边该交规万取拉格望觉术领共确传师观清今切院让识候带导争运笑飞风步改收根干造言联持组每济车亲极林服快办议往元英士证近失转夫令准布始怎存未远叫台单影具罗字爱击流备兵连调深商算质团集百需价花华城石级整府离况亚请技际约示复病息究线似官火断精满支视消越器容照须增研写称企功吗包片史委乎查轻易早曾除农找装广显阿标谈吃图念六引历首医局突专费号尽另周较注语仅考落青随选列武红响虽推势参希古众构房半节土投案黑维划敌致陈律足态护七兴派孩验责营星够章音跟志底站例防族供效续施留讲型料终答紧黄绝奇察母京段依批群项故按河米围江织害斗双境客纪采举杀攻父苏密低朝友诉止细愿千值仍男钱破网热助倒育属坐帝限船脸职速刻乐否刚威毛状率甚独球般普怕弹校苦创假久错承印晚试股拿脑预谁益阳若哪微尼继送急血惊伤素药适波夜省初喜卫源食险待述陆习置居劳财环排福纳欢雷警获模充负云停木游龙树疑层冷洲冲射略范竟句室异激汉村哈策演简卡罪判担恐验仇临借繁谓"
        )
    )
}
