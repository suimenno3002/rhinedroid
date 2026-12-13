import AVFoundation
import CoreFoundation
import Foundation

/// Reads embedded lyrics directly from an audio file's metadata header (FLAC `VORBIS_COMMENT`,
/// Ogg/Opus `VORBIS_COMMENT` / `OpusTags`, ID3v2.2/2.3/2.4 `USLT` / `TXXX:LYRICS` / `SYLT` in any
/// ISO-639 language and text encoding, and MP4/M4A `©lyr` via `AVURLAsset`) using lightweight HTTP
/// Range requests when Navidrome's Subsonic endpoints miss or strip embedded lyrics.
public enum EmbeddedLyrics {
    public enum ParseStep: Equatable, Sendable {
        case found(String)
        case needMore(offset: Int, length: Int)
        case none
    }

    private static let initialProbeBytes = 262_144 // 256 KB
    private static let flacStepBytes = 131_072     // 128 KB
    private static let maxID3TagBytes = 8_388_608  // 8 MB
    private static let maxFLACJumpBytes = 16_777_216 // 16 MB

    /// Fetches raw embedded lyric text from `streamURL` (`stream?id=...&format=raw`).
    public static func fetch(from streamURL: URL, session: URLSession = .shared, suffix: String? = nil) async -> String? {
        let ext = (suffix ?? "").lowercased()
        let isMP4Family = ["m4a", "mp4", "alac", "aac", "m4b"].contains(ext)
        if isMP4Family, let mp4Lyrics = await fetchViaAVAsset(url: streamURL) {
            return mp4Lyrics
        }

        if let (head, statusCode) = await fetchRange(url: streamURL, start: 0, length: initialProbeBytes, session: session) {
            switch extract(from: head) {
            case let .found(text):
                return text
            case let .needMore(offset, length):
                if offset == 0 {
                    // Large ID3v2 tag (e.g. cover art APIC placed before USLT). Only fetch more if initial response was partial.
                    if statusCode == 206, length > head.count, length <= maxID3TagBytes,
                       let (fullTag, _) = await fetchRange(url: streamURL, start: 0, length: length, session: session),
                       case let .found(text) = extract(from: fullTag) {
                        return text
                    }
                } else {
                    // FLAC metadata chain where PICTURE sits ahead of VORBIS_COMMENT: jump past PICTURE blocks via HTTP 206.
                    var nextOffset = offset
                    var nextLength = max(length, flacStepBytes)
                    for _ in 0..<5 where nextOffset > 0 && nextOffset < maxFLACJumpBytes {
                        guard let (chunk, code) = await fetchRange(url: streamURL, start: nextOffset, length: nextLength, session: session) else {
                            break
                        }
                        let slice: Data
                        if code == 206 {
                            slice = chunk
                        } else if chunk.count > nextOffset {
                            slice = Data(chunk.dropFirst(nextOffset))
                        } else {
                            break
                        }
                        switch extractFLACContinuation(from: slice, baseOffset: nextOffset) {
                        case let .found(text):
                            return text
                        case let .needMore(off, len):
                            guard off > nextOffset else { nextOffset = maxFLACJumpBytes; break }
                            nextOffset = off
                            nextLength = max(len, flacStepBytes)
                        case .none:
                            nextOffset = maxFLACJumpBytes
                        }
                    }
                }
            case .none:
                break
            }
        }

        if !isMP4Family, !["flac", "ogg", "opus"].contains(ext) {
            return await fetchViaAVAsset(url: streamURL)
        }
        return nil
    }

    // MARK: - Container Dispatch

    public static func extract(from data: Data) -> ParseStep {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return .none }

        // ID3v2 header ("ID3") — also handles FLAC files with a prepended ID3v2 block.
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            let (step, id3End) = parseID3v2(bytes)
            switch step {
            case .found, .needMore:
                return step
            case .none:
                if id3End + 4 <= bytes.count,
                   bytes[id3End] == 0x66, bytes[id3End + 1] == 0x4C, bytes[id3End + 2] == 0x61, bytes[id3End + 3] == 0x43 {
                    return parseFLACBlocks(bytes, startAt: id3End + 4, baseOffset: 0)
                }
                return .none
            }
        }

        // Native FLAC ("fLaC")
        if bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            return parseFLACBlocks(bytes, startAt: 4, baseOffset: 0)
        }

        // Ogg Vorbis / Opus ("OggS")
        if bytes[0] == 0x4F, bytes[1] == 0x67, bytes[2] == 0x67, bytes[3] == 0x53 {
            return parseOgg(bytes)
        }

        return .none
    }

    static func extractFLACContinuation(from data: Data, baseOffset: Int) -> ParseStep {
        parseFLACBlocks([UInt8](data), startAt: 0, baseOffset: baseOffset)
    }

    // MARK: - FLAC & Vorbis Comment

    private static func parseFLACBlocks(_ bytes: [UInt8], startAt: Int, baseOffset: Int) -> ParseStep {
        var pos = startAt
        while true {
            guard pos + 4 <= bytes.count else {
                return .needMore(offset: baseOffset + pos, length: flacStepBytes)
            }
            let header = bytes[pos]
            let isLast = (header & 0x80) != 0
            let blockType = header & 0x7F
            guard blockType <= 6 || blockType < 127 else { return .none }
            let length = (Int(bytes[pos + 1]) << 16) | (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
            let bodyStart = pos + 4
            let bodyEnd = bodyStart + length

            if blockType == 4 { // VORBIS_COMMENT
                guard bodyEnd <= bytes.count else {
                    return .needMore(offset: baseOffset + pos, length: 4 + length)
                }
                if let lyrics = parseVorbisComment(Array(bytes[bodyStart..<bodyEnd])) {
                    return .found(lyrics)
                }
                if isLast { return .none }
                pos = bodyEnd
            } else {
                if isLast { return .none }
                guard bodyEnd <= bytes.count else {
                    return .needMore(offset: baseOffset + bodyEnd, length: flacStepBytes)
                }
                pos = bodyEnd
            }
        }
    }

    private static func parseVorbisComment(_ bytes: [UInt8]) -> String? {
        var p = 0
        guard let vendorLen = readU32LE(bytes, &p), vendorLen >= 0, p + vendorLen <= bytes.count else { return nil }
        p += vendorLen
        guard let count = readU32LE(bytes, &p), count >= 0 else { return nil }

        var primary: [String] = []
        var translated: [String] = []
        let limit = min(count, 4096)
        for _ in 0..<limit {
            guard let len = readU32LE(bytes, &p), len >= 0, p + len <= bytes.count else { break }
            let comment = String(decoding: bytes[p..<(p + len)], as: UTF8.self)
            p += len
            guard let eq = comment.firstIndex(of: "=") else { continue }
            let key = comment[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            let val = comment[comment.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }

            if key == "TRANS_LYRICS" || key == "LYRICSTRANSLATION" || key.hasSuffix(":ZHO") || key.hasSuffix(":CHI") || key.hasSuffix("-ZHO") || key.hasSuffix("-CHI") || key.hasSuffix("_CN") {
                if !translated.contains(val) { translated.append(val) }
            } else if key == "LYRICS" || key == "UNSYNCEDLYRICS" || key == "SYNCEDLYRICS" || key == "LYRIC"
                        || key.hasPrefix("LYRICS:") || key.hasPrefix("LYRICS-") || key.hasPrefix("LYRICS_") {
                if !primary.contains(val) { primary.append(val) }
            }
        }

        let all = primary + translated.filter { !primary.contains($0) }
        return all.isEmpty ? nil : all.joined(separator: "\n")
    }

    private static func parseOgg(_ bytes: [UInt8]) -> ParseStep {
        var pos = 0
        var packet: [UInt8] = []
        while pos + 27 <= bytes.count {
            guard bytes[pos] == 0x4F, bytes[pos + 1] == 0x67, bytes[pos + 2] == 0x67, bytes[pos + 3] == 0x53 else { break }
            let segCount = Int(bytes[pos + 26])
            let segTableStart = pos + 27
            let dataStart = segTableStart + segCount
            guard dataStart <= bytes.count else { break }
            var cursor = dataStart
            for i in 0..<segCount {
                let segLen = Int(bytes[segTableStart + i])
                guard cursor + segLen <= bytes.count else { return .none }
                packet.append(contentsOf: bytes[cursor..<(cursor + segLen)])
                cursor += segLen
                if segLen < 255 {
                    if packet.count > 7, packet[0] == 0x03,
                       String(decoding: packet[1..<7], as: UTF8.self) == "vorbis",
                       let lyrics = parseVorbisComment(Array(packet.dropFirst(7))) {
                        return .found(lyrics)
                    }
                    if packet.count > 8,
                       String(decoding: packet[0..<8], as: UTF8.self) == "OpusTags",
                       let lyrics = parseVorbisComment(Array(packet.dropFirst(8))) {
                        return .found(lyrics)
                    }
                    packet.removeAll(keepingCapacity: true)
                }
            }
            pos = cursor
        }
        return .none
    }

    // MARK: - ID3v2 (v2.2 / v2.3 / v2.4)

    private static func parseID3v2(_ bytes: [UInt8]) -> (ParseStep, Int) {
        guard bytes.count >= 10 else { return (.none, 0) }
        let version = Int(bytes[3])
        guard version == 2 || version == 3 || version == 4 else { return (.none, 0) }
        let flags = bytes[5]
        let tagSize = synchsafe(bytes[6], bytes[7], bytes[8], bytes[9])
        let tagEnd = 10 + tagSize

        let rawSliceEnd = min(tagEnd, bytes.count)
        guard rawSliceEnd > 10 else { return (.none, tagEnd) }
        var body = Array(bytes[10..<rawSliceEnd])
        let truncated = tagEnd > bytes.count

        if version <= 3, (flags & 0x80) != 0 {
            body = removeUnsync(body)
        }

        var p = 0
        // Skip optional extended header
        if (flags & 0x40) != 0, body.count >= 4 {
            if version == 4 {
                let ext = synchsafe(body[0], body[1], body[2], body[3])
                p += max(4, ext)
            } else if version == 3 {
                let ext = readU32BE(body, at: 0)
                p += 4 + ext
            }
        }

        var collected: [String] = []
        let headerLen = version == 2 ? 6 : 10

        while p + headerLen <= body.count {
            if body[p] == 0 { break } // Padding reached

            let frameID: String
            let frameSize: Int
            var f2: UInt8 = 0

            if version == 2 {
                frameID = String(decoding: body[p..<(p + 3)], as: UTF8.self)
                frameSize = (Int(body[p + 3]) << 16) | (Int(body[p + 4]) << 8) | Int(body[p + 5])
            } else {
                frameID = String(decoding: body[p..<(p + 4)], as: UTF8.self)
                if version == 4, ((body[p + 4] | body[p + 5] | body[p + 6] | body[p + 7]) & 0x80) == 0 {
                    frameSize = synchsafe(body[p + 4], body[p + 5], body[p + 6], body[p + 7])
                } else {
                    frameSize = readU32BE(body, at: p + 4)
                }
                f2 = body[p + 9]
            }

            guard frameSize >= 0 else { break }
            let frameStart = p + headerLen
            let frameEnd = frameStart + frameSize

            if frameEnd > body.count {
                if truncated, tagEnd <= maxID3TagBytes, collected.isEmpty {
                    return (.needMore(offset: 0, length: tagEnd), tagEnd)
                }
                break
            }

            var payload = Array(body[frameStart..<frameEnd])
            p = frameEnd

            if version == 4 {
                if (f2 & 0x02) != 0 { payload = removeUnsync(payload) }
                if (f2 & 0x01) != 0, payload.count >= 4 { payload.removeFirst(4) } // Data length indicator
                if (f2 & 0x0C) != 0 { continue } // Compressed / encrypted
            } else if version == 3 {
                if (f2 & 0xC0) != 0 { continue } // Compressed / encrypted
                if (f2 & 0x20) != 0, !payload.isEmpty { payload.removeFirst() } // Group identity
            }

            if frameID == "USLT" || frameID == "ULT" {
                if let text = decodeUSLT(payload), !text.isEmpty, !collected.contains(text) {
                    collected.append(text)
                }
            } else if frameID == "TXXX" || frameID == "TXX" {
                if let text = decodeTXXX(payload), !text.isEmpty, !collected.contains(text) {
                    collected.append(text)
                }
            } else if frameID == "SYLT" || frameID == "SLT" {
                if let text = decodeSYLT(payload), !text.isEmpty, !collected.contains(text) {
                    collected.append(text)
                }
            }
        }

        if !collected.isEmpty {
            return (.found(collected.joined(separator: "\n")), tagEnd)
        }
        if truncated, tagEnd <= maxID3TagBytes {
            return (.needMore(offset: 0, length: tagEnd), tagEnd)
        }
        return (.none, tagEnd)
    }

    private static func decodeUSLT(_ payload: [UInt8]) -> String? {
        // [encoding (1)] [language (3)] [null-terminated descriptor] [lyrics text]
        guard payload.count >= 5 else { return nil }
        let enc = payload[0]
        let hintBE = payload.count >= 6 && payload[4] == 0xFE && payload[5] == 0xFF
        let afterDesc = skipNullTerminated(payload, from: 4, encoding: enc)
        guard afterDesc <= payload.count else { return nil }
        return decodeID3String(Array(payload[afterDesc...]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeTXXX(_ payload: [UInt8]) -> String? {
        // [encoding (1)] [null-terminated description] [value]
        guard payload.count >= 3 else { return nil }
        let enc = payload[0]
        let hintBE = payload[1] == 0xFE && payload[2] == 0xFF
        let (descEnd, afterNull) = findNullTerminator(payload, from: 1, encoding: enc)
        let desc = decodeID3String(Array(payload[1..<descEnd]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard desc.contains("LYRIC"), afterNull <= payload.count else { return nil }
        return decodeID3String(Array(payload[afterNull...]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeSYLT(_ payload: [UInt8]) -> String? {
        // [encoding (1)] [lang (3)] [timestampFormat (1)] [contentType (1)] [descriptor\0] ([text\0][time (4 BE)])*
        guard payload.count >= 7, payload[4] == 2 else { return nil } // 2 = milliseconds
        let enc = payload[0]
        let hintBE = payload.count >= 8 && payload[6] == 0xFE && payload[7] == 0xFF
        var cursor = skipNullTerminated(payload, from: 6, encoding: enc)
        var lines: [String] = []
        while cursor < payload.count {
            let (textEnd, afterNull) = findNullTerminator(payload, from: cursor, encoding: enc)
            guard afterNull + 4 <= payload.count else { break }
            let text = decodeID3String(Array(payload[cursor..<textEnd]), encoding: enc, hintBigEndian: hintBE)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let ms = readU32BE(payload, at: afterNull)
            cursor = afterNull + 4
            let mins = ms / 60_000
            let secs = (ms / 1_000) % 60
            let millis = ms % 1_000
            lines.append(String(format: "[%02d:%02d.%03d]%@", mins, secs, millis, text))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func findNullTerminator(_ bytes: [UInt8], from start: Int, encoding: UInt8) -> (end: Int, next: Int) {
        if encoding == 1 || encoding == 2 {
            var i = start
            while i + 1 < bytes.count {
                if bytes[i] == 0 && bytes[i + 1] == 0 { return (i, i + 2) }
                i += 2
            }
            return (bytes.count, bytes.count)
        } else {
            var i = start
            while i < bytes.count {
                if bytes[i] == 0 { return (i, i + 1) }
                i += 1
            }
            return (bytes.count, bytes.count)
        }
    }

    private static func skipNullTerminated(_ bytes: [UInt8], from start: Int, encoding: UInt8) -> Int {
        findNullTerminator(bytes, from: start, encoding: encoding).next
    }

    private static func decodeID3String(_ raw: [UInt8], encoding: UInt8, hintBigEndian: Bool = false) -> String {
        var bytes = raw
        if encoding == 1 || encoding == 2 {
            while bytes.count >= 2, bytes[bytes.count - 2] == 0, bytes[bytes.count - 1] == 0 {
                bytes.removeLast(2)
            }
        } else {
            while bytes.last == 0 { bytes.removeLast() }
        }
        guard !bytes.isEmpty else { return "" }
        let data = Data(bytes)

        switch encoding {
        case 3:
            return String(data: data, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self)
        case 1:
            if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
                return String(data: Data(bytes.dropFirst(2)), encoding: .utf16LittleEndian) ?? ""
            } else if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
                return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) ?? ""
            }
            let fallback: String.Encoding = hintBigEndian ? .utf16BigEndian : .utf16LittleEndian
            return String(data: data, encoding: fallback) ?? ""
        case 2:
            return String(data: data, encoding: .utf16BigEndian) ?? ""
        default:
            // Many Asian taggers store UTF-8, GB18030, or Shift-JIS inside encoding=0 (nominally ISO-8859-1).
            if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
            let gbEncoding = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
            if let sjis = String(data: data, encoding: .shiftJIS), containsCJKOrKana(sjis) { return sjis }
            if let gb = String(data: data, encoding: gbEncoding), containsCJKOrKana(gb) { return gb }
            return String(data: data, encoding: .isoLatin1) ?? ""
        }
    }

    private static func containsCJKOrKana(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
        }
    }

    private static func removeUnsync(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            out.append(bytes[i])
            if bytes[i] == 0xFF, i + 1 < bytes.count, bytes[i + 1] == 0x00 {
                i += 2
            } else {
                i += 1
            }
        }
        return out
    }

    // MARK: - Binary & Network Helpers

    private static func synchsafe(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Int {
        ((Int(b0) & 0x7F) << 21) | ((Int(b1) & 0x7F) << 14) | ((Int(b2) & 0x7F) << 7) | (Int(b3) & 0x7F)
    }

    private static func readU32BE(_ bytes: [UInt8], at index: Int) -> Int {
        (Int(bytes[index]) << 24) | (Int(bytes[index + 1]) << 16) | (Int(bytes[index + 2]) << 8) | Int(bytes[index + 3])
    }

    private static func readU32LE(_ bytes: [UInt8], _ pos: inout Int) -> Int? {
        guard pos + 4 <= bytes.count else { return nil }
        let v = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8) | (Int(bytes[pos + 2]) << 16) | (Int(bytes[pos + 3]) << 24)
        pos += 4
        return v
    }

    private static func fetchRange(url: URL, start: Int, length: Int, session: URLSession) async -> (Data, Int)? {
        guard start >= 0, length > 0 else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 12
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        return (data, http.statusCode)
    }

    private static func fetchViaAVAsset(url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        if let raw = try? await asset.load(.lyrics) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let items = try? await asset.load(.metadata) {
            for item in items {
                let rawId = item.identifier?.rawValue.uppercased() ?? ""
                let idMatch = item.identifier == .iTunesMetadataLyrics
                    || item.identifier == .id3MetadataUnsynchronizedLyric
                    || rawId.contains("LYR")
                    || rawId.contains("USLT")
                if idMatch, let raw = try? await item.load(.stringValue) {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }
}
