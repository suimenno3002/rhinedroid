import Foundation

/// One lyric line; `time` is nil for unsynchronised text, and `secondary` holds a paired
/// translation line sharing the same timestamp.
public struct LyricLine: Equatable, Sendable {
    public var time: Double?
    public var text: String
    public var secondary: String?

    public init(time: Double?, text: String, secondary: String? = nil) {
        self.time = time
        self.text = text
        self.secondary = secondary
    }
}

/// Parses LRC (`[mm:ss.xx]text`, multiple stamps per line, `[offset:±ms]`, bilingual same-timestamp
/// lines), OpenSubsonic `StructuredLyric` payloads, or plain unsynchronised text.
public enum LyricsParser {
    public static func parse(_ source: String) -> [LyricLine] {
        var offset = 0.0
        var timed: [LyricLine] = []
        var plain: [LyricLine] = []
        for raw in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var rest = Substring(raw)
            var stamps: [Double] = []
            var hadTag = false
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let time = timestamp(tag) {
                    stamps.append(time)
                    hadTag = true
                    rest = rest[rest.index(after: close)...]
                } else if tag.lowercased().hasPrefix("offset:"), let ms = Double(tag.dropFirst(7).trimmed) {
                    offset = ms / 1000
                    hadTag = true
                    rest = rest[rest.index(after: close)...]
                } else if isMetadataHeaderTag(tag) {
                    hadTag = true
                    rest = rest[rest.index(after: close)...]
                } else {
                    break
                }
            }
            let text = String(rest.trimmed)
            if stamps.isEmpty {
                if !hadTag, !text.isEmpty { plain.append(LyricLine(time: nil, text: text)) }
            } else {
                timed += stamps.map { LyricLine(time: $0, text: text) }
            }
        }
        guard !timed.isEmpty else { return plain }
        // LRC offset: positive values make lyrics appear sooner.
        let shifted = timed
            .map { LyricLine(time: max(0, $0.time! - offset), text: $0.text) }
            .sorted { $0.time! < $1.time! }
        let merged = mergeTimed(shifted)
        return merged.contains { !$0.text.isEmpty } ? merged : []
    }

    /// Converts OpenSubsonic `getLyricsBySongId` streams into `LyricLine` rows, pairing multi-language
    /// or duplicate-timestamp translations automatically.
    public static func fromStructured(_ list: [StructuredLyric]) -> [LyricLine] {
        let nonEmpty = list.filter { ($0.line?.isEmpty == false) }
        guard !nonEmpty.isEmpty else { return [] }

        let syncedStreams = nonEmpty.filter { stream in
            stream.synced == true || (stream.line?.contains { $0.start != nil } == true)
        }

        if !syncedStreams.isEmpty {
            // Keep original vocal stream ahead of Chinese translation stream when multiple streams exist.
            let ordered: [StructuredLyric]
            if syncedStreams.count > 1, syncedStreams.contains(where: { !Self.isChineseLang($0.lang) }) {
                ordered = syncedStreams.sorted { a, b in
                    let aZh = Self.isChineseLang(a.lang)
                    let bZh = Self.isChineseLang(b.lang)
                    return aZh != bZh ? !aZh : false
                }
            } else {
                ordered = syncedStreams
            }

            var timed: [LyricLine] = []
            for stream in ordered {
                let offset = Double(stream.offset ?? 0) / 1000.0
                for row in stream.line ?? [] {
                    let clean = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let startMs = row.start {
                        let t = max(0, Double(startMs) / 1000.0 - offset)
                        timed.append(LyricLine(time: t, text: clean))
                    } else if !clean.isEmpty, let last = timed.last {
                        timed.append(LyricLine(time: last.time, text: clean))
                    }
                }
            }
            let sorted = timed.compactMap { line -> LyricLine? in
                guard line.time != nil else { return nil }
                return line
            }.sorted { $0.time! < $1.time! }
            let merged = mergeTimed(sorted)
            if merged.contains(where: { !$0.text.isEmpty }) { return merged }
        }

        // Unsynced fallback: re-run through LRC parser in case raw `[mm:ss.xx]` tags are inside `value`.
        let joined = nonEmpty
            .compactMap { $0.line?.map(\.value).joined(separator: "\n") }
            .joined(separator: "\n")
        return parse(joined)
    }

    /// Merges lines whose timestamps match within 20 ms into `(text, secondary)` bilingual pairs.
    static func mergeTimed(_ sorted: [LyricLine]) -> [LyricLine] {
        var merged: [LyricLine] = []
        for item in sorted {
            guard let t = item.time else {
                merged.append(item)
                continue
            }
            if let last = merged.last, let lastTime = last.time, abs(t - lastTime) < 0.02 {
                var updated = last
                if item.text.isEmpty {
                    continue
                } else if updated.text.isEmpty {
                    updated.text = item.text
                    updated.secondary = item.secondary
                } else if item.text != updated.text {
                    let incoming = [item.text, item.secondary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                    if let existing = updated.secondary, !existing.isEmpty {
                        if !existing.components(separatedBy: "\n").contains(incoming) {
                            updated.secondary = "\(existing)\n\(incoming)"
                        }
                    } else {
                        updated.secondary = incoming
                    }
                }
                merged[merged.count - 1] = updated
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    /// Candidate titles for legacy `getLyrics(artist, title)` when Navidrome appended a subtitle or
    /// bilingual translation in parentheses (e.g. `"ちっちゃな私（小小的我）"` → `["ちっちゃな私（小小的我）", "ちっちゃな私"]`).
    public static func titleCandidates(for title: String) -> [String] {
        let base = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return [] }
        var out = [base]
        let stripped = base.replacingOccurrences(
            of: "\\s*[\\(（【][^\\)）】]+[\\)）】]\\s*$",
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty, stripped != base { out.append(stripped) }
        return out
    }

    /// Candidate artist strings for legacy `getLyrics(artist, title)` when multi-artist or CV credits
    /// prevent exact match against Navidrome's `participants` table.
    public static func artistCandidates(for artist: String?) -> [String] {
        let base = (artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return [""] }
        var out = [base]
        let noParen = base.replacingOccurrences(
            of: "\\s*[\\(（][^\\)）]*[\\)）]",
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !noParen.isEmpty, !out.contains(noParen) { out.append(noParen) }
        for source in [base, noParen] {
            for sep in [" / ", "/", "、", ", ", ",", " & ", " feat. ", " feat."] {
                if let range = source.range(of: sep, options: .caseInsensitive) {
                    let first = source[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !first.isEmpty, !out.contains(first) { out.append(first) }
                }
            }
        }
        return out
    }

    private static func isChineseLang(_ lang: String?) -> Bool {
        guard let l = lang?.lowercased() else { return false }
        return l.hasPrefix("zh") || l.hasPrefix("chi") || l == "cn"
    }

    private static func isMetadataHeaderTag(_ tag: Substring) -> Bool {
        guard let colon = tag.firstIndex(of: ":") else { return false }
        let key = tag[..<colon].trimmed
        guard (2...16).contains(key.count) else { return false }
        return key.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "_" || $0 == "-") }
    }

    /// `mm:ss`, `mm:ss.x`, `mm:ss.xx`, `mm:ss.xxx`, `mm:ss:xx`.
    static func timestamp(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, let minutes = Int(parts[0]), minutes >= 0 else { return nil }
        if parts.count == 3 {
            guard let seconds = Int(parts[1]), let fraction = Int(parts[2]) else { return nil }
            return Double(minutes * 60 + seconds) + Double(fraction) / pow10(parts[2].count)
        }
        guard let seconds = Double(parts[1]), seconds >= 0, seconds < 60 else { return nil }
        return Double(minutes * 60) + seconds
    }

    private static func pow10(_ n: Int) -> Double { (0..<n).reduce(1.0) { r, _ in r * 10 } }

    /// Index of the line active at `time` (binary search), or nil before the first line.
    public static func activeIndex(_ lines: [LyricLine], at time: Double) -> Int? {
        var low = 0, high = lines.count - 1, found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if let t = lines[mid].time, t <= time { found = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return found
    }
}

private extension Substring {
    var trimmed: Substring {
        var s = self
        while s.first?.isWhitespace == true { s.removeFirst() }
        while s.last?.isWhitespace == true { s.removeLast() }
        return s
    }
}
