import Foundation

/// AMLL / Apple Music 风格的 TTML 歌词解析器。
///
/// 只依赖系统 XMLParser，不引入第三方库。输出沿用 `LyricsDocument`，
/// 逐字时间写进 `LyricWord`，和声（背景人声）用 `isBackground` 标记，
/// 翻译写进 `LyricLine.translation`。
enum TTMLLyricsParser {
    static func looksLikeTTML(_ source: String) -> Bool {
        let lower = source.lowercased()
        return lower.contains("<tt") || (lower.contains("<p ") && lower.contains("begin="))
    }

    static func parse(_ source: String, duration: TimeInterval) -> LyricsDocument? {
        guard let data = source.data(using: .utf8) else { return nil }
        let delegate = TTMLDocumentBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = true
        guard parser.parse(), let root = delegate.root else { return nil }

        let paragraphs = root.descendants { $0.localName == "p" && $0.attribute("begin") != nil }
        guard !paragraphs.isEmpty else { return nil }

        var rawLines: [(start: TimeInterval, end: TimeInterval?, text: String, words: [LyricWord], translation: String?)] = []
        for paragraph in paragraphs {
            guard let start = parseTime(paragraph.attribute("begin")) else { continue }
            let end = parseTime(paragraph.attribute("end"))

            // 译文/罗马音通常挂在 p 下的 span 上；先从正文词里排除这些角色。
            let translation = paragraph.descendants {
                ($0.attribute("role") ?? $0.attribute("ttm:role")) == "x-translation"
            }.first.map { $0.plainText }.flatMap { $0.isEmpty ? nil : $0 }

            var words: [LyricWord] = []
            collectWords(in: paragraph, into: &words)

            // 去掉完全落在译文里的词（有些 TTML 把译文也写成 timed span）。
            let text: String
            if words.isEmpty {
                text = paragraph.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty || !words.isEmpty else { continue }
            rawLines.append((start, end, text, words, translation))
        }
        guard !rawLines.isEmpty else { return nil }

        rawLines.sort { $0.start < $1.start }
        var lines: [LyricLine] = []
        for (index, raw) in rawLines.enumerated() {
            let nextStart = index + 1 < rawLines.count ? rawLines[index + 1].start : nil
            let end = raw.end ?? nextStart ?? max(duration, raw.start + 4)
            var words = raw.words
            if words.isEmpty {
                words = [LyricWord(startTime: raw.start, endTime: max(end, raw.start + 0.1), text: raw.text)]
            } else {
                // 词的结束时间不能越过整行结束。
                words = words.map { word in
                    var copy = word
                    copy.endTime = min(max(copy.endTime, copy.startTime + 0.05), max(end, copy.startTime + 0.05))
                    return copy
                }
            }
            lines.append(
                LyricLine(
                    startTime: raw.start,
                    endTime: max(end, raw.start + 0.1),
                    text: raw.text,
                    translation: raw.translation,
                    words: words,
                    sourceOrder: index
                )
            )
        }
        return LyricsDocument(metadata: [:], lines: lines)
    }

    private static func collectWords(
        in node: TTMLNode,
        into words: inout [LyricWord],
        background: Bool = false
    ) {
        for child in node.children where child.localName == "span" {
            let role = child.attribute("role") ?? child.attribute("ttm:role") ?? ""
            let loweredRole = role.lowercased()
            if loweredRole.contains("translation") || loweredRole.contains("roman") {
                continue
            }
            let isBackground = background
                || role.contains("x-bg")
                || loweredRole.contains("background")
            // 外层 span 只是包裹逐字 span 时，展开子级，不重复计词。
            if !child.timedSpans.isEmpty {
                collectWords(in: child, into: &words, background: isBackground)
                continue
            }
            if let begin = parseTime(child.attribute("begin")) {
                let end = parseTime(child.attribute("end")) ?? begin + 0.4
                let text = child.plainText
                if !text.isEmpty {
                    var word = LyricWord(startTime: begin, endTime: end, text: text)
                    word.isBackground = isBackground ? true : nil
                    words.append(word)
                }
            }
            if !child.children.isEmpty {
                collectWords(in: child, into: &words, background: isBackground)
            }
        }
    }

    static func parseTime(_ raw: String?) -> TimeInterval? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        var multiplier = 1.0
        if text.hasSuffix("ms") {
            text = String(text.dropLast(2))
            multiplier = 0.001
        } else if text.hasSuffix("s") {
            text = String(text.dropLast())
        }
        let parts = text.split(separator: ":").map(String.init)
        guard let last = parts.last, let seconds = Double(last) else { return nil }
        var total = seconds
        if parts.count >= 2, let minutes = Double(parts[parts.count - 2]) {
            total += minutes * 60
        }
        if parts.count >= 3, let hours = Double(parts[parts.count - 3]) {
            total += hours * 3600
        }
        return total * multiplier
    }
}

/// 轻量 XML 节点，保留文本与子节点顺序。
final class TTMLNode {
    let name: String
    let attributes: [String: String]
    var children: [TTMLNode] = []
    var text: String = ""

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    var localName: String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func attribute(_ name: String) -> String? {
        if let direct = attributes[name] { return direct }
        return attributes.first { $0.key.split(separator: ":").last.map(String.init) == name.split(separator: ":").last.map(String.init) }?.value
    }

    var plainText: String {
        text + children.map(\.plainText).joined()
    }

    var timedSpans: [TTMLNode] {
        children.filter { $0.localName == "span" && $0.attribute("begin") != nil }
    }

    func descendants(where predicate: (TTMLNode) -> Bool) -> [TTMLNode] {
        var result: [TTMLNode] = []
        for child in children {
            if predicate(child) { result.append(child) }
            result.append(contentsOf: child.descendants(where: predicate))
        }
        return result
    }

}

final class TTMLDocumentBuilder: NSObject, XMLParserDelegate {
    var root: TTMLNode?
    private var stack: [TTMLNode] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let node = TTMLNode(name: qName ?? elementName, attributes: attributeDict)
        if let parent = stack.last {
            parent.children.append(node)
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if !stack.isEmpty { stack.removeLast() }
    }
}
