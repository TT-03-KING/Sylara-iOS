import CoreFoundation
import Foundation

/// Robust text decoding helpers.
///
/// Lyrics and metadata coming from audio files often use legacy encodings
/// (GB18030/Big5) or are double encoded. Decoding them with the wrong
/// encoding silently produces mojibake, so every candidate is scored and the
/// most plausible result wins instead of the first one that "succeeds".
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

    /// Frequent simplified Chinese characters. Lyrics are made of these; the
    /// ideographs produced by mis-decoding UTF-8 bytes as GB18030 are not.
    private static let commonCJKCharacters: Set<Character> = Set(
        Array(
            "的一是了我不人在他有这为之大来以个中上们到说国和地也子时道出而要于就下得可你年生自会那后能对着事其里所去行过家十用发天如然作方成者多日都三二无同么经法当起与好看学进种将还分此心前面又定见只主没公从问很最重并手应战向头文体政美相见被利什等产或新己制身果加西斯月话合回特代内信表化老给世位次度门任常先海通教儿原东声提立及比员解水名真论处走义各入几口认条平系气题活更别打女变四神总何电数安少报才结反受目太量再感建务做接必场件计管期市直德资命山金指克许统区保至队形社便空决治展马科司五基眼书非则听白却界达光放强即像难且权思王象完设式色路记南品住告类求据程北边该交规万取拉格望觉术领共确传师观清今切院让识候带导争运笑飞风步改收根干造言联持组每济车亲极林服快办议往元英士证近失转夫令准布始怎存未远叫台单影具罗字爱击流备兵连调深商算质团集百需价花华城石级整府离况亚请技际约示复病息究线似官火断精满支视消越器容照须增研写称企功吗包片史委乎查轻易早曾除农找装广显阿标谈吃图念六引历首医局突专费号尽另周较注语仅考落青随选列武红响虽推势参希古众构房半节土投案黑维划敌致陈律足态护七兴派孩验责营星够章音跟志底站例防族供效续施留讲型料终答紧黄绝奇察母京段依批群项故按河米围江织害斗双境客纪采举杀攻父苏密低朝友诉止细愿千值仍男钱破网热助倒育属坐帝限船脸职速刻乐否刚威毛状率甚独球般普怕弹校苦创假久错承印晚试股拿脑预谁益阳若哪微尼继送急血惊伤素药适波夜省初喜卫源食险待述陆习置居劳财环排福纳欢雷警获模充负云停木游龙树疑层冷洲冲射略范竟句室异激汉村哈策演简卡罪判担恐验仇临借繁谓"
        )
    )

    /// Decodes raw bytes by trying several encodings and keeping the most
    /// plausible text.
    static func decode(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }

        var payload = data
        if let first = payload.first, first <= 3, payload.count > 1 {
            payload.removeFirst()
        }
        guard !payload.isEmpty else { return nil }

        var candidates: [String] = []
        for encoding in [
            String.Encoding.utf8,
            gb18030,
            big5,
            .utf16,
            .utf16LittleEndian,
            .utf16BigEndian,
            windowsLatin1,
            .isoLatin1
        ] {
            guard let value = String(data: payload, encoding: encoding),
                  !value.isEmpty,
                  !value.contains("\u{FFFD}") else {
                continue
            }
            candidates.append(value)
        }

        return best(of: candidates)
    }

    /// Repairs text that was decoded with the wrong encoding after the fact.
    /// Handles UTF-8 read as Latin-1/GBK and legacy encodings read as Latin-1.
    static func repaired(_ text: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: "\u{0000}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return cleaned }
        if cleaned.unicodeScalars.allSatisfy(\.isASCII) {
            return cleaned
        }

        var candidates = [cleaned]
        let bridgeEncodings: [String.Encoding] = [
            windowsLatin1,
            .isoLatin1,
            gb18030,
            big5,
            .macOSRoman
        ]
        let targetEncodings: [String.Encoding] = [
            .utf8,
            gb18030,
            big5
        ]

        for bridge in bridgeEncodings {
            guard let bytes = cleaned.data(using: bridge) else { continue }
            for target in targetEncodings where target != bridge {
                guard let value = String(data: bytes, encoding: target),
                      !value.isEmpty,
                      !value.contains("\u{FFFD}") else {
                    continue
                }
                candidates.append(value)
            }
        }

        guard let best = best(of: candidates) else { return cleaned }
        return best == cleaned ? cleaned : best
    }

    /// True when the text contains replacement characters or the telltale
    /// Latin-1/GBK mojibake sequences produced by mis-decoded UTF-8 bytes.
    static func looksGarbled(_ text: String) -> Bool {
        garbledRatio(text) >= 0.28
    }

    /// Stricter variant used to reject lyrics that stayed garbled after every
    /// repair attempt. The threshold is intentionally high so that accented
    /// Latin text is never mistaken for mojibake.
    static func looksLikeMojibake(_ text: String) -> Bool {
        garbledRatio(text) >= 0.45
    }

    static func containsReplacementCharacter(_ text: String) -> Bool {
        text.contains("\u{FFFD}")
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
            if value >= 0x0080, value <= 0x00FF {
                suspicious += 1
            }
        }

        guard total > 0 else { return 0 }
        if suspicious == 0 { return 0 }

        let cjkCount = text.unicodeScalars.reduce(into: 0) { result, scalar in
            let value = scalar.value
            if (0x3400...0x4DBF).contains(value)
                || (0x4E00...0x9FFF).contains(value)
                || (0xF900...0xFAFF).contains(value) {
                result += 1
            }
        }
        if cjkCount > 0, suspicious < total / 2 { return 0 }
        return Double(suspicious) / Double(total)
    }

    /// Heuristic plausibility score; higher is better.
    static func score(_ text: String) -> Double {
        guard !text.isEmpty else { return -.infinity }
        var score = 0.0
        var total = 0
        let common = Self.commonCJKCharacters

        for scalar in text.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x09, 0x0A, 0x0D:
                score += 0.1
            case 0x20:
                score += 0.2
            case 0x21...0x7E:
                score += 1.0
            case 0x3000...0x303F, 0xFF01...0xFF60:
                score += 1.4
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                // Mis-decoded UTF-8 bytes land on uncommon ideographs, while
                // real lyrics are dominated by frequent characters.
                score += common.contains(Character(scalar)) ? 1.6 : 0.45
            case 0x3040...0x30FF, 0xAC00...0xD7AF:
                score += 1.6
            case 0x0400...0x052F, 0x0600...0x06FF:
                score += 1.2
            case 0x00C0...0x024F:
                score += 0.85
            case 0x0080...0x00BF:
                score -= 1.4
            case 0x2028, 0x2029:
                score -= 0.6
            case 0xFFFD:
                score -= 4.0
            case 0x0100...0x2FFF, 0xE000...0xF8FF:
                score -= 0.9
            default:
                score -= 0.4
            }
            total += 1
        }

        guard total > 0 else { return -.infinity }
        return score / Double(total)
    }

    /// Returns the highest scoring candidate that is not worse than the first
    /// one, so already correct text is never degraded.
    static func best(of candidates: [String]) -> String? {
        guard let first = candidates.first else { return nil }
        var bestText = first
        var bestScore = score(first)

        for candidate in candidates.dropFirst() {
            let candidateScore = score(candidate)
            if candidateScore > bestScore + 0.02 {
                bestText = candidate
                bestScore = candidateScore
            }
        }
        return bestText
    }
}
