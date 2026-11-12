import Foundation

/// Lyrics from lrclib.net, used when the music source itself has none.
///
/// The desktop version does the same thing (`services/music/lrclib.js`): the
/// platform returns nothing for a lot of album tracks and live versions, and a
/// synced LRC from lrclib is far better than "暂无歌词". The service needs no
/// key and no login.
///
/// Only the lookup logic is ported, not the scoring constants verbatim: the
/// numbers below were tuned against the same problem (title/artist strings from
/// a streaming catalogue rarely match lrclib's spelling exactly).
struct LRCLIBLyricsFallback {
    private let http = OnlineHTTPClient(timeout: 9)
    private let baseURL = URL(string: "https://lrclib.net/api")!

    func lyrics(title: String, artist: String, album: String) async -> String? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !artist.isEmpty else { return nil }

        // Exact lookup first: it is one request and has no ambiguity when it
        // hits. The duration is deliberately not sent — the provider's duration
        // and lrclib's routinely differ by a second or two, which turns a
        // certain hit into a 404.
        if let exact = await exactLookup(title: title, artist: artist, album: album) {
            return exact
        }
        let cleaned = Self.cleanedTitle(title)
        if !cleaned.isEmpty, cleaned != title,
           let retried = await exactLookup(title: cleaned, artist: artist, album: album) {
            return retried
        }
        // Search is the fallback for a spelling mismatch, and the response has
        // to be scored: the top hit is often a cover or a remix.
        if let best = await searchLookup(query: "\(title) \(artist)", wanted: title, artist: artist) {
            return best
        }
        if !cleaned.isEmpty, cleaned != title,
           let best = await searchLookup(query: "\(cleaned) \(artist)", wanted: cleaned, artist: artist) {
            return best
        }
        return nil
    }

    private func exactLookup(title: String, artist: String, album: String) async -> String? {
        guard let url = baseURL.appendingPathComponent("get").appendingQuery([
            "track_name": title,
            "artist_name": artist,
            "album_name": album
        ]) else {
            return nil
        }
        // A miss is a 404, which the shared client raises as an error; a lyrics
        // source being empty is not a failure worth surfacing.
        guard let record = try? await http.decode(LRCLIBRecord.self, from: url) else {
            return nil
        }
        return record.syncedLyrics?.nonEmpty ?? record.plainLyrics?.nonEmpty
    }

    private func searchLookup(query: String, wanted: String, artist: String) async -> String? {
        guard let url = baseURL.appendingPathComponent("search")
            .appendingQuery(["q": query]) else {
            return nil
        }
        guard let records = try? await http.decode([LRCLIBRecord].self, from: url) else {
            return nil
        }
        guard let best = bestMatch(in: records, wanted: wanted, artist: artist) else {
            return nil
        }
        return best.syncedLyrics?.nonEmpty ?? best.plainLyrics?.nonEmpty
    }

    /// Scores candidates on title (weight 3), artist (1.4) and a title-only
    /// similarity guard. The guard matters more than the score: without it a
    /// search for a rare song happily returns a totally different track, and
    /// wrong lyrics are worse than none — this project has already shipped a
    /// bug where a song's lyrics were 88 seconds out of step.
    private func bestMatch(
        in records: [LRCLIBRecord],
        wanted: String,
        artist: String
    ) -> LRCLIBRecord? {
        let wantedTitle = Self.normalized(wanted)
        let wantedArtist = Self.normalized(artist)
        var best: (record: LRCLIBRecord, score: Double)?

        for record in records {
            let hasLyrics = record.syncedLyrics?.isEmpty == false
                || record.plainLyrics?.isEmpty == false
            guard hasLyrics else { continue }
            let recordTitle = Self.normalized(record.trackName ?? "")
            let recordArtist = Self.normalized(record.artistName ?? "")
            let score = Self.tokenSimilarity(wantedTitle, recordTitle) * 3
                + Self.tokenSimilarity(wantedArtist, recordArtist) * 1.4
            if best == nil || score > best!.score {
                best = (record, score)
            }
        }

        guard let best else { return nil }
        let bestTitle = Self.normalized(best.record.trackName ?? "")
        let overlap = Self.tokenSimilarity(wantedTitle, bestTitle)
        guard overlap >= 0.34 || bestTitle.contains(wantedTitle) || wantedTitle.contains(bestTitle)
        else {
            return nil
        }
        return best.record
    }

    // MARK: - 文本归一化

    /// Strips the suffixes streaming catalogues add, so "(Live)" or
    /// "- Remastered 2011" does not stop the exact lookup from matching.
    private static func cleanedTitle(_ value: String) -> String {
        var text = value
        for pattern in [
            "\\((?:official|lyrics?|audio|video|visualizer|remaster(?:ed)?|live)[^)]*\\)",
            "\\[(?:official|lyrics?|audio|video|visualizer|remaster(?:ed)?|live)[^\\]]*\\]"
        ] {
            text = text.replacingOccurrences(
                of: pattern,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return text
            .replacingOccurrences(
                of: "\\s+-\\s+(?:single|remaster(?:ed)?|radio edit|live)\\s*$",
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalized(_ value: String) -> String {
        var text = value.lowercased()
        text = text.replacingOccurrences(
            of: "\\([^)]*\\)|\\[[^\\]]*\\]",
            with: " ",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "\\b(feat|ft|featuring)\\b.*$",
            with: " ",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: "[^\\p{L}\\p{N}]+",
            with: " ",
            options: .regularExpression
        )
        return text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokenSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let left = Set(lhs.split(separator: " ").map(String.init))
        let right = Set(rhs.split(separator: " ").map(String.init))
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let hits = left.intersection(right).count
        return Double(hits) / Double(max(left.count, right.count))
    }
}

private struct LRCLIBRecord: Decodable {
    let trackName: String?
    let artistName: String?
    let syncedLyrics: String?
    let plainLyrics: String?
}

private extension String {
    var nonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
