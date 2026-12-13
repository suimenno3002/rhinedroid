import AVFoundation
import CoreFoundation
import Foundation

/// Reads embedded lyrics directly from an audio file's metadata headers and footers:
/// - Head tags: ID3v2.2/2.3/2.4 (`USLT`, `SYLT`, `TXXX`, `COMM` LRC, with non-synchsafe ID3v2.4
///   frame-size disambiguation and malformed UTF-16 null-descriptor recovery), FLAC `VORBIS_COMMENT`
///   (jumping past `PICTURE` blocks via HTTP 206), Ogg/Opus `VORBIS_COMMENT` / `OpusTags`, and
///   MP4/M4A ISO BMFF `moov/udta/meta/ilst/©lyr` (jumping past `mdat` when `moov` sits at EOF).
/// - Tail tags: `APEv2` (`APETAGEX`), `Lyrics3v2` (`LYRICSBEGIN…LYRICS200`), and trailing `ID3v2`
///   chunks (common in Chinese/Japanese MP3s, Foobar2000, TTPlayer, and WAV/AIFF files).
public enum EmbeddedLyrics {
    public enum ParseStep: Equatable, Sendable {
        case found(String)
        case needMore(offset: Int, length: Int)
        case none
    }

    public struct ProbeReport: Equatable, Sendable {
        public var text: String?
        public var diagnostic: String

        public init(text: String?, diagnostic: String) {
            self.text = text
            self.diagnostic = diagnostic
        }
    }

    private struct InternalResult {
        var step: ParseStep
        var tags: [String]
        var containerLabel: String
    }

    private static let initialProbeBytes = 262_144    // 256 KB
    private static let stepProbeBytes = 262_144       // 256 KB
    private static let tailProbeBytes = 262_144       // 256 KB
    private static let maxID3TagBytes = 25_165_824    // 24 MB
    private static let maxJumpOffset = 268_435_456    // 256 MB (allows jumping past MP4 mdat / WAV data)

    /// Fetches raw embedded lyric text from `streamURL` (`stream?id=...&format=raw`).
    public static func fetch(from streamURL: URL, session: URLSession = .shared, suffix: String? = nil) async -> String? {
        await fetchWithReport(from: streamURL, session: session, suffix: suffix).text
    }

    /// Fetches raw embedded lyric text along with a concise tag-frame diagnostic summary.
    public static func fetchWithReport(from streamURL: URL, session: URLSession = .shared, suffix: String? = nil) async -> ProbeReport {
        let ext = (suffix ?? "").lowercased()
        var notes: [String] = []

        guard let headResp = await fetchRange(url: streamURL, start: 0, length: initialProbeBytes, session: session) else {
            if let av = await fetchViaAVAsset(url: streamURL) {
                return ProbeReport(text: av, diagnostic: "AVAsset: hit")
            }
            return ProbeReport(text: nil, diagnostic: "音频流读取失败")
        }

        let totalSize = headResp.totalLength
        if let totalSize {
            notes.append(String(format: "%.1f MB", Double(totalSize) / 1_048_576.0))
        }

        var headCheck = inspect(data: headResp.data)
        if !headCheck.containerLabel.isEmpty {
            let tagList = headCheck.tags.isEmpty ? "" : " [\(headCheck.tags.prefix(12).joined(separator: ", "))]"
            notes.append("\(headCheck.containerLabel)\(tagList)")
        }

        switch headCheck.step {
        case let .found(text):
            return ProbeReport(text: text, diagnostic: notes.joined(separator: " · "))

        case let .needMore(offset, length):
            if offset == 0 {
                // Full ID3v2 tag needed (e.g. large APIC cover art sits ahead of USLT/TXXX).
                if headResp.statusCode == 206, length > headResp.data.count, length <= maxID3TagBytes,
                   let fullResp = await fetchRange(url: streamURL, start: 0, length: length, session: session) {
                    headCheck = inspect(data: fullResp.data)
                    if !headCheck.containerLabel.isEmpty {
                        let tagList = headCheck.tags.isEmpty ? "" : " [\(headCheck.tags.prefix(14).joined(separator: ", "))]"
                        if notes.count >= 2 { notes[notes.count - 1] = "\(headCheck.containerLabel)\(tagList)" }
                    }
                    if case let .found(text) = headCheck.step {
                        return ProbeReport(text: text, diagnostic: notes.joined(separator: " · "))
                    }
                }
            } else {
                // Jump over large FLAC PICTURE or MP4 mdat boxes via HTTP 206 Range requests.
                var nextOffset = offset
                var nextLength = max(length, stepProbeBytes)
                let isMP4 = headCheck.containerLabel.hasPrefix("MP4")
                for _ in 0..<6 where nextOffset > 0 && nextOffset < maxJumpOffset {
                    if let totalSize, nextOffset >= totalSize { break }
                    guard let jumpResp = await fetchRange(url: streamURL, start: nextOffset, length: nextLength, session: session) else {
                        break
                    }
                    let slice: Data
                    if jumpResp.statusCode == 206 {
                        slice = jumpResp.data
                    } else if jumpResp.data.count > nextOffset {
                        slice = Data(jumpResp.data.dropFirst(nextOffset))
                    } else {
                        break
                    }
                    let cont = isMP4
                        ? inspectMP4Boxes([UInt8](slice), startAt: 0, baseOffset: nextOffset)
                        : inspectFLACBlocks([UInt8](slice), startAt: 0, baseOffset: nextOffset)
                    if !cont.tags.isEmpty {
                        notes.append("跳读[\(cont.tags.prefix(10).joined(separator: ", "))]")
                    }
                    switch cont.step {
                    case let .found(text):
                        return ProbeReport(text: text, diagnostic: notes.joined(separator: " · "))
                    case let .needMore(off, len):
                        if off == nextOffset, len > slice.count, len <= maxID3TagBytes {
                            nextLength = len
                        } else if off > nextOffset {
                            nextOffset = off
                            nextLength = max(len, stepProbeBytes)
                        } else {
                            nextOffset = maxJumpOffset
                        }
                    case .none:
                        nextOffset = maxJumpOffset
                    }
                }
            }

        case .none:
            break
        }

        // Tail probe: APEv2 ("APETAGEX"), Lyrics3v2 ("LYRICSBEGIN"), or trailing ID3v2 (MP3 / APE / WV / WAV / AIFF).
        if let totalSize, totalSize > headResp.data.count, !["flac", "ogg", "opus"].contains(ext) {
            let tailStart = max(0, totalSize - tailProbeBytes)
            if let tailResp = await fetchRange(url: streamURL, start: tailStart, length: totalSize - tailStart, session: session) {
                let tailSlice = tailResp.statusCode == 206 ? tailResp.data : Data(tailResp.data.suffix(totalSize - tailStart))
                let (tailLyrics, tailTags) = extractTailTags(from: tailSlice)
                if !tailTags.isEmpty {
                    notes.append("尾[\(tailTags.joined(separator: ", "))]")
                }
                if let tailLyrics, !tailLyrics.isEmpty {
                    return ProbeReport(text: tailLyrics, diagnostic: notes.joined(separator: " · "))
                }
            }
        } else if headResp.statusCode == 200 {
            // Whole file was already returned in headResp.data; check its tail directly.
            let (tailLyrics, tailTags) = extractTailTags(from: Data(headResp.data.suffix(min(headResp.data.count, tailProbeBytes))))
            if !tailTags.isEmpty {
                notes.append("尾[\(tailTags.joined(separator: ", "))]")
            }
            if let tailLyrics, !tailLyrics.isEmpty {
                return ProbeReport(text: tailLyrics, diagnostic: notes.joined(separator: " · "))
            }
        }

        // Final fallback via AVFoundation for Apple-native containers.
        if !["flac", "ogg", "opus"].contains(ext), let avText = await fetchViaAVAsset(url: streamURL) {
            return ProbeReport(text: avText, diagnostic: (notes + ["AVAsset"]).joined(separator: " · "))
        }

        return ProbeReport(text: nil, diagnostic: notes.isEmpty ? "未识别到容器标签" : notes.joined(separator: " · "))
    }

    // MARK: - Synchronous Entry Point (also used by unit tests)

    public static func extract(from data: Data) -> ParseStep {
        let res = inspect(data: data)
        if case .found = res.step { return res.step }
        if case .needMore = res.step { return res.step }
        let (tailText, _) = extractTailTags(from: data)
        if let tailText, !tailText.isEmpty { return .found(tailText) }
        return .none
    }

    private static func inspect(data: Data) -> InternalResult {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return InternalResult(step: .none, tags: [], containerLabel: "空数据") }

        // ID3v2 header ("ID3") — also handles FLAC files with a prepended ID3v2 block.
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            let (res, id3End) = parseID3v2(bytes)
            switch res.step {
            case .found, .needMore:
                return res
            case .none:
                if id3End + 4 <= bytes.count,
                   bytes[id3End] == 0x66, bytes[id3End + 1] == 0x4C, bytes[id3End + 2] == 0x61, bytes[id3End + 3] == 0x43 {
                    let flac = inspectFLACBlocks(bytes, startAt: id3End + 4, baseOffset: 0)
                    return InternalResult(step: flac.step, tags: res.tags + flac.tags, containerLabel: "\(res.containerLabel)+FLAC")
                }
                return res
            }
        }

        // Native FLAC ("fLaC")
        if bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            return inspectFLACBlocks(bytes, startAt: 4, baseOffset: 0)
        }

        // Ogg Vorbis / Opus ("OggS")
        if bytes[0] == 0x4F, bytes[1] == 0x67, bytes[2] == 0x67, bytes[3] == 0x53 {
            return parseOgg(bytes)
        }

        // MP4 / M4A / ALAC ISO BMFF ("....ftyp" or "....moov")
        if bytes.count >= 8 {
            let boxType = String(decoding: bytes[4..<8], as: UTF8.self)
            if boxType == "ftyp" || boxType == "moov" || boxType == "mdat" || boxType == "free" {
                return inspectMP4Boxes(bytes, startAt: 0, baseOffset: 0)
            }
        }

        // Raw MPEG audio frame sync (MP3 with no ID3v2 header at byte 0)
        if bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 {
            return InternalResult(step: .none, tags: [], containerLabel: "MP3(无ID3v2头)")
        }

        // RIFF / WAV
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46 {
            return InternalResult(step: .none, tags: [], containerLabel: "RIFF/WAV")
        }

        return InternalResult(step: .none, tags: [], containerLabel: String(format: "0x%02X%02X%02X%02X", bytes[0], bytes[1], bytes[2], bytes[3]))
    }

    // MARK: - FLAC & Vorbis Comment

    private static func inspectFLACBlocks(_ bytes: [UInt8], startAt: Int, baseOffset: Int) -> InternalResult {
        var pos = startAt
        var seen: [String] = []
        while true {
            guard pos + 4 <= bytes.count else {
                return InternalResult(step: .needMore(offset: baseOffset + pos, length: stepProbeBytes), tags: seen, containerLabel: "FLAC")
            }
            let header = bytes[pos]
            let isLast = (header & 0x80) != 0
            let blockType = header & 0x7F
            guard blockType < 127 else { return InternalResult(step: .none, tags: seen, containerLabel: "FLAC") }
            let length = (Int(bytes[pos + 1]) << 16) | (Int(bytes[pos + 2]) << 8) | Int(bytes[pos + 3])
            let bodyStart = pos + 4
            let bodyEnd = bodyStart + length

            if blockType == 4 { // VORBIS_COMMENT
                guard bodyEnd <= bytes.count else {
                    return InternalResult(step: .needMore(offset: baseOffset + pos, length: 4 + length), tags: seen, containerLabel: "FLAC")
                }
                let (lyrics, keys) = parseVorbisComment(Array(bytes[bodyStart..<bodyEnd]))
                seen += keys
                if let lyrics {
                    return InternalResult(step: .found(lyrics), tags: seen, containerLabel: "FLAC")
                }
                if isLast { return InternalResult(step: .none, tags: seen, containerLabel: "FLAC") }
                pos = bodyEnd
            } else {
                if blockType == 6 { seen.append("PICTURE") }
                if isLast { return InternalResult(step: .none, tags: seen, containerLabel: "FLAC") }
                guard bodyEnd <= bytes.count else {
                    return InternalResult(step: .needMore(offset: baseOffset + bodyEnd, length: stepProbeBytes), tags: seen, containerLabel: "FLAC")
                }
                pos = bodyEnd
            }
        }
    }

    private static func parseVorbisComment(_ bytes: [UInt8]) -> (String?, [String]) {
        var p = 0
        guard let vendorLen = readU32LE(bytes, &p), vendorLen >= 0, p + vendorLen <= bytes.count else { return (nil, []) }
        p += vendorLen
        guard let count = readU32LE(bytes, &p), count >= 0 else { return (nil, []) }

        var primary: [String] = []
        var translated: [String] = []
        var keys: [String] = []
        let limit = min(count, 4096)
        for _ in 0..<limit {
            guard let len = readU32LE(bytes, &p), len >= 0, p + len <= bytes.count else { break }
            let comment = String(decoding: bytes[p..<(p + len)], as: UTF8.self)
            p += len
            guard let eq = comment.firstIndex(of: "=") else { continue }
            let key = comment[..<eq].trimmingCharacters(in: .whitespaces).uppercased()
            if !key.isEmpty, !keys.contains(key) { keys.append(key) }
            let val = comment[comment.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }

            let isTranslation = key == "TRANS_LYRICS" || key == "LYRICSTRANSLATION"
                || key.hasSuffix(":ZHO") || key.hasSuffix(":CHI") || key.hasSuffix("-ZHO") || key.hasSuffix("-CHI") || key.hasSuffix("_CN")
            if isTranslation {
                if !translated.contains(val) { translated.append(val) }
            } else if key.contains("LYRIC") || key == "LRC" || key == "USLT" || key == "©LYR" || key.contains("歌词")
                        || (key == "COMMENT" && looksLikeTimedLRC(val)) {
                if !primary.contains(val) { primary.append(val) }
            }
        }

        let all = primary + translated.filter { !primary.contains($0) }
        return (all.isEmpty ? nil : all.joined(separator: "\n"), keys)
    }

    private static func parseOgg(_ bytes: [UInt8]) -> InternalResult {
        var pos = 0
        var packet: [UInt8] = []
        var keys: [String] = []
        while pos + 27 <= bytes.count {
            guard bytes[pos] == 0x4F, bytes[pos + 1] == 0x67, bytes[pos + 2] == 0x67, bytes[pos + 3] == 0x53 else { break }
            let segCount = Int(bytes[pos + 26])
            let segTableStart = pos + 27
            let dataStart = segTableStart + segCount
            guard dataStart <= bytes.count else { break }
            var cursor = dataStart
            for i in 0..<segCount {
                let segLen = Int(bytes[segTableStart + i])
                guard cursor + segLen <= bytes.count else { return InternalResult(step: .none, tags: keys, containerLabel: "Ogg") }
                packet.append(contentsOf: bytes[cursor..<(cursor + segLen)])
                cursor += segLen
                if segLen < 255 {
                    if packet.count > 7, packet[0] == 0x03,
                       String(decoding: packet[1..<7], as: UTF8.self) == "vorbis" {
                        let (lyrics, k) = parseVorbisComment(Array(packet.dropFirst(7)))
                        keys += k
                        if let lyrics { return InternalResult(step: .found(lyrics), tags: keys, containerLabel: "OggVorbis") }
                    } else if packet.count > 8,
                              String(decoding: packet[0..<8], as: UTF8.self) == "OpusTags" {
                        let (lyrics, k) = parseVorbisComment(Array(packet.dropFirst(8)))
                        keys += k
                        if let lyrics { return InternalResult(step: .found(lyrics), tags: keys, containerLabel: "Opus") }
                    }
                    packet.removeAll(keepingCapacity: true)
                }
            }
            pos = cursor
        }
        return InternalResult(step: .none, tags: keys, containerLabel: "Ogg")
    }

    // MARK: - MP4 / M4A ISO BMFF (`moov -> udta -> meta -> ilst -> ©lyr`)

    private static func inspectMP4Boxes(_ bytes: [UInt8], startAt: Int, baseOffset: Int) -> InternalResult {
        var pos = startAt
        var seen: [String] = []
        while pos + 8 <= bytes.count {
            let size32 = UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16 | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
            let type = String(data: Data(bytes[(pos + 4)..<(pos + 8)]), encoding: .isoLatin1) ?? ""
            var headerLen = 8
            let boxLen: Int
            if size32 == 1 {
                guard pos + 16 <= bytes.count else {
                    return InternalResult(step: .needMore(offset: baseOffset + pos, length: stepProbeBytes), tags: seen, containerLabel: "MP4")
                }
                var size64: UInt64 = 0
                for i in 8..<16 { size64 = (size64 << 8) | UInt64(bytes[pos + i]) }
                guard size64 <= UInt64(maxJumpOffset) else { break }
                boxLen = Int(size64)
                headerLen = 16
            } else if size32 == 0 {
                boxLen = bytes.count - pos
            } else {
                boxLen = Int(size32)
            }
            guard boxLen >= headerLen else { break }
            if !seen.contains(type) { seen.append(type) }
            let boxEnd = pos + boxLen

            if type == "moov" {
                if boxEnd > bytes.count {
                    guard boxLen <= maxID3TagBytes else { break }
                    return InternalResult(step: .needMore(offset: baseOffset + pos, length: boxLen), tags: seen, containerLabel: "MP4")
                }
                let (lyrics, atoms) = parseMP4Moov(Array(bytes[(pos + headerLen)..<boxEnd]))
                seen += atoms
                if let lyrics, !lyrics.isEmpty {
                    return InternalResult(step: .found(lyrics), tags: seen, containerLabel: "MP4")
                }
                pos = boxEnd
            } else {
                if boxEnd > bytes.count {
                    return InternalResult(step: .needMore(offset: baseOffset + boxEnd, length: stepProbeBytes), tags: seen, containerLabel: "MP4")
                }
                pos = boxEnd
            }
        }
        return InternalResult(step: .none, tags: seen, containerLabel: "MP4")
    }

    private static func parseMP4Moov(_ moov: [UInt8]) -> (String?, [String]) {
        guard let udta = findMP4Child(in: moov, type: [0x75, 0x64, 0x74, 0x61]),
              let metaRaw = findMP4Child(in: udta, type: [0x6D, 0x65, 0x74, 0x61]),
              metaRaw.count > 4 else { return (nil, []) }
        // `meta` is normally a FullBox with 4-byte version/flags; fall back to 0 offset if non-FullBox.
        let ilst = findMP4Child(in: Array(metaRaw.dropFirst(4)), type: [0x69, 0x6C, 0x73, 0x74])
            ?? findMP4Child(in: metaRaw, type: [0x69, 0x6C, 0x73, 0x74])
        guard let ilst else { return (nil, []) }

        var atoms: [String] = []
        var pos = 0
        while pos + 8 <= ilst.count {
            let len = readU32BE(ilst, at: pos)
            guard len >= 8, pos + len <= ilst.count else { break }
            let t0 = ilst[pos + 4], t1 = ilst[pos + 5], t2 = ilst[pos + 6], t3 = ilst[pos + 7]
            let label = t0 == 0xA9
                ? "©\(String(decoding: [t1, t2, t3], as: UTF8.self))"
                : (String(data: Data([t0, t1, t2, t3]), encoding: .isoLatin1) ?? "")
            if !atoms.contains(label) { atoms.append(label) }

            let isLyricAtom = (t0 == 0xA9 && t1 == 0x6C && t2 == 0x79 && t3 == 0x72) // ©lyr
                || label.uppercased().contains("LYR")
            if isLyricAtom,
               let dataBox = findMP4Child(in: Array(ilst[(pos + 8)..<(pos + len)]), type: [0x64, 0x61, 0x74, 0x61]),
               dataBox.count > 8 {
                let text = decodeSmartText(Array(dataBox.dropFirst(8))).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return (text, atoms) }
            }
            pos += len
        }
        return (nil, atoms)
    }

    private static func findMP4Child(in box: [UInt8], type: [UInt8]) -> [UInt8]? {
        var pos = 0
        while pos + 8 <= box.count {
            let len = readU32BE(box, at: pos)
            guard len >= 8, pos + len <= box.count else { break }
            if box[pos + 4] == type[0], box[pos + 5] == type[1], box[pos + 6] == type[2], box[pos + 7] == type[3] {
                return Array(box[(pos + 8)..<(pos + len)])
            }
            pos += len
        }
        return nil
    }

    // MARK: - ID3v2 (v2.2 / v2.3 / v2.4)

    private static func parseID3v2(_ bytes: [UInt8]) -> (InternalResult, Int) {
        guard bytes.count >= 10 else {
            return (InternalResult(step: .none, tags: [], containerLabel: "ID3"), 0)
        }
        let version = Int(bytes[3])
        let label = "ID3v2.\(version)"
        guard version == 2 || version == 3 || version == 4 else {
            return (InternalResult(step: .none, tags: [], containerLabel: label), 0)
        }
        let flags = bytes[5]
        let tagSize = synchsafe(bytes[6], bytes[7], bytes[8], bytes[9])
        let tagEnd = 10 + tagSize
        let sizeKB = max(1, tagSize / 1024)
        let headerLabel = "\(label)(\(sizeKB)KB)"

        let rawSliceEnd = min(tagEnd, bytes.count)
        guard rawSliceEnd > 10 else {
            return (InternalResult(step: .none, tags: [], containerLabel: headerLabel), tagEnd)
        }
        var body = Array(bytes[10..<rawSliceEnd])
        let truncated = tagEnd > bytes.count

        if version <= 3, (flags & 0x80) != 0 {
            body = removeUnsync(body)
        }

        var p = 0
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
        var commentFallback: [String] = []
        var seenFrames: [String] = []
        let headerLen = version == 2 ? 6 : 10
        let idLen = version == 2 ? 3 : 4

        while p + headerLen <= body.count {
            if body[p] == 0 { break } // Zero padding reached
            guard isValidFrameID(body, at: p, length: idLen) else { break }

            let frameID = String(decoding: body[p..<(p + idLen)], as: UTF8.self)
            let frameSize = resolveID3FrameSize(body, at: p, version: version, truncated: truncated)
            let f2: UInt8 = version == 2 ? 0 : body[p + 9]

            guard frameSize >= 0 else { break }
            if !seenFrames.contains(frameID) { seenFrames.append(frameID) }

            let frameStart = p + headerLen
            let frameEnd = frameStart + frameSize

            if frameEnd > body.count {
                if truncated, tagEnd <= maxID3TagBytes, collected.isEmpty {
                    return (InternalResult(step: .needMore(offset: 0, length: tagEnd), tags: seenFrames, containerLabel: headerLabel), tagEnd)
                }
                break
            }

            var payload = Array(body[frameStart..<frameEnd])
            p = frameEnd

            if version == 4 {
                if (f2 & 0x02) != 0 { payload = removeUnsync(payload) }
                if (f2 & 0x01) != 0, payload.count >= 4 { payload.removeFirst(4) }
                if (f2 & 0x0C) != 0 { continue }
            } else if version == 3 {
                if (f2 & 0xC0) != 0 { continue }
                if (f2 & 0x20) != 0, !payload.isEmpty { payload.removeFirst() }
            }

            if frameID == "USLT" || frameID == "ULT" {
                if let text = decodeUSLTOrCOMM(payload), !text.isEmpty, !collected.contains(text) {
                    collected.append(text)
                }
            } else if frameID == "TXXX" || frameID == "TXX" {
                let (desc, val) = decodeTXXXPair(payload)
                if !desc.isEmpty {
                    let badge = "TXXX:\(desc.prefix(12))"
                    if let idx = seenFrames.firstIndex(of: frameID) { seenFrames[idx] = badge } else { seenFrames.append(badge) }
                }
                let up = desc.uppercased()
                if !val.isEmpty, (up.contains("LYRIC") || up == "LRC" || up.contains("歌词") || looksLikeTimedLRC(val)) {
                    if !collected.contains(val) { collected.append(val) }
                }
            } else if frameID == "SYLT" || frameID == "SLT" {
                if let text = decodeSYLT(payload), !text.isEmpty, !collected.contains(text) {
                    collected.append(text)
                }
            } else if frameID == "COMM" || frameID == "COM" {
                if let text = decodeUSLTOrCOMM(payload), looksLikeTimedLRC(text), !commentFallback.contains(text) {
                    commentFallback.append(text)
                }
            }
        }

        let finalLyrics = collected.isEmpty ? commentFallback : collected
        if !finalLyrics.isEmpty {
            return (InternalResult(step: .found(finalLyrics.joined(separator: "\n")), tags: seenFrames, containerLabel: headerLabel), tagEnd)
        }
        if truncated, tagEnd <= maxID3TagBytes {
            return (InternalResult(step: .needMore(offset: 0, length: tagEnd), tags: seenFrames, containerLabel: headerLabel), tagEnd)
        }
        return (InternalResult(step: .none, tags: seenFrames, containerLabel: headerLabel), tagEnd)
    }

    private static func isValidFrameID(_ body: [UInt8], at offset: Int, length: Int) -> Bool {
        guard offset + length <= body.count else { return false }
        let first = body[offset]
        guard (first >= 0x41 && first <= 0x5A) || (first >= 0x30 && first <= 0x39) else { return false }
        for i in 1..<length {
            let b = body[offset + i]
            let ok = (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b == 0x20
            if !ok { return false }
        }
        return true
    }

    /// Disambiguates ID3v2.4 synchsafe vs non-synchsafe 32-bit big-endian frame sizes (a common bug in
    /// third-party MP3 taggers on large `APIC` / `USLT` frames whose size bytes all happen to be `< 0x80`).
    private static func resolveID3FrameSize(_ body: [UInt8], at p: Int, version: Int, truncated: Bool) -> Int {
        if version == 2 {
            return (Int(body[p + 3]) << 16) | (Int(body[p + 4]) << 8) | Int(body[p + 5])
        }
        let be = readU32BE(body, at: p + 4)
        if version == 3 { return be }

        let b4 = body[p + 4], b5 = body[p + 5], b6 = body[p + 6], b7 = body[p + 7]
        if ((b4 | b5 | b6 | b7) & 0x80) != 0 { return be }
        let ss = synchsafe(b4, b5, b6, b7)
        if ss == be { return ss }

        let ssNext = p + 10 + ss
        let beNext = p + 10 + be
        if isLikelyID3Boundary(body, at: ssNext, truncated: truncated) { return ss }
        if beNext <= body.count, isLikelyID3Boundary(body, at: beNext, truncated: truncated) { return be }
        if ssNext < body.count, beNext > body.count, truncated { return be }
        return ss
    }

    private static func isLikelyID3Boundary(_ body: [UInt8], at offset: Int, truncated: Bool) -> Bool {
        if offset == body.count { return !truncated }
        guard offset < body.count else { return false }
        if body[offset] == 0 {
            // Require consecutive zero padding bytes so random 0x00 bytes inside JPEG/PNG APIC data don't false-match.
            let checkEnd = min(body.count, offset + 8)
            return body[offset..<checkEnd].allSatisfy { $0 == 0 }
        }
        guard offset + 10 <= body.count else { return false }
        guard isValidFrameID(body, at: offset, length: 4) else { return false }
        return (body[offset + 8] & 0x8F) == 0
    }

    private static func decodeUSLTOrCOMM(_ payload: [UInt8]) -> String? {
        // [encoding (1)] [language (3)] [null-terminated descriptor] [text]
        guard payload.count >= 5 else { return nil }
        let enc = payload[0]
        var hintBE = payload.count >= 6 && payload[4] == 0xFE && payload[5] == 0xFF
        let afterDesc: Int

        // Recover from non-standard taggers that write a single 0x00 descriptor byte before a UTF-16 BOM.
        if (enc == 1 || enc == 2), payload.count >= 7, payload[4] == 0x00,
           (payload[5] == 0xFF && payload[6] == 0xFE) || (payload[5] == 0xFE && payload[6] == 0xFF) {
            hintBE = payload[5] == 0xFE && payload[6] == 0xFF
            afterDesc = 5
        } else {
            let skipped = skipNullTerminated(payload, from: 4, encoding: enc)
            // If no null terminator existed at all, decode from byte 4 rather than dropping the entire frame.
            afterDesc = skipped < payload.count ? skipped : 4
        }

        guard afterDesc < payload.count else { return nil }
        return decodeID3String(Array(payload[afterDesc...]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeTXXXPair(_ payload: [UInt8]) -> (String, String) {
        guard payload.count >= 3 else { return ("", "") }
        let enc = payload[0]
        let hintBE = payload[1] == 0xFE && payload[2] == 0xFF
        let (descEnd, afterNull) = findNullTerminator(payload, from: 1, encoding: enc)
        let desc = decodeID3String(Array(payload[1..<descEnd]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard afterNull < payload.count else { return (desc, "") }
        let val = decodeID3String(Array(payload[afterNull...]), encoding: enc, hintBigEndian: hintBE)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (desc, val)
    }

    private static func decodeSYLT(_ payload: [UInt8]) -> String? {
        guard payload.count >= 7, payload[4] == 2 else { return nil }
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
            lines.append(String(format: "[%02d:%02d.%03d]%@", ms / 60_000, (ms / 1_000) % 60, ms % 1_000, text))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: - Tail Tags: APEv2 (`APETAGEX`), Lyrics3v2 (`LYRICSBEGIN`), Trailing ID3v2 / ID3v1

    private static func extractTailTags(from data: Data) -> (String?, [String]) {
        let bytes = [UInt8](data)
        guard bytes.count >= 32 else { return (nil, []) }
        var tags: [String] = []
        var found: [String] = []

        // Check ID3v1 marker at EOF (-128: "TAG")
        if bytes.count >= 128 {
            let t = bytes.count - 128
            if bytes[t] == 0x54, bytes[t + 1] == 0x41, bytes[t + 2] == 0x47 {
                tags.append("ID3v1")
            }
        }

        // 1. APEv2 / APEv1 ("APETAGEX")
        let apeMagic: [UInt8] = [0x41, 0x50, 0x45, 0x54, 0x41, 0x47, 0x45, 0x58]
        if let apePos = lastIndexOf(apeMagic, in: bytes), apePos + 32 <= bytes.count {
            var pVersion = apePos + 8
            var pSize = apePos + 12
            var pCount = apePos + 16
            var pFlags = apePos + 20
            let _ = readU32LE(bytes, &pVersion)
            if let tagSize = readU32LE(bytes, &pSize),
               let itemCount = readU32LE(bytes, &pCount),
               let tagFlags = readU32LE(bytes, &pFlags),
               tagSize >= 32 {
                let isHeader = (tagFlags & (1 << 29)) != 0
                let itemsStart = isHeader ? (apePos + 32) : (apePos + 32 - tagSize)
                let itemsEnd = isHeader ? min(bytes.count, apePos + tagSize) : apePos
                if itemsStart >= 0, itemsStart < itemsEnd, itemsEnd <= bytes.count {
                    var cursor = itemsStart
                    var apeKeys: [String] = []
                    for _ in 0..<min(itemCount, 512) where cursor + 9 <= itemsEnd {
                        guard let valLen = readU32LE(bytes, &cursor),
                              let itemFlags = readU32LE(bytes, &cursor),
                              valLen >= 0 else { break }
                        var keyEnd = cursor
                        while keyEnd < itemsEnd && bytes[keyEnd] != 0 { keyEnd += 1 }
                        guard keyEnd < itemsEnd else { break }
                        let key = String(decoding: bytes[cursor..<keyEnd], as: UTF8.self)
                        let valStart = keyEnd + 1
                        let valEnd = valStart + valLen
                        guard valEnd <= itemsEnd else { break }
                        cursor = valEnd
                        apeKeys.append("APE:\(key)")

                        if (itemFlags & 0x06) == 0 { // UTF-8 / text item
                            let val = decodeSmartText(Array(bytes[valStart..<valEnd]))
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let up = key.uppercased()
                            if !val.isEmpty, (up.contains("LYRIC") || up == "LRC" || up.contains("歌词") || looksLikeTimedLRC(val)) {
                                if !found.contains(val) { found.append(val) }
                            }
                        }
                    }
                    tags += apeKeys.isEmpty ? ["APEv2"] : Array(apeKeys.prefix(8))
                }
            }
        }

        // 2. Lyrics3v2 ("LYRICSBEGIN" ... "LYRICS200")
        let l3Begin = Array("LYRICSBEGIN".utf8)
        let l3End = Array("LYRICS200".utf8)
        if let bIdx = lastIndexOf(l3Begin, in: bytes),
           let eIdx = lastIndexOf(l3End, in: bytes),
           bIdx + 11 < eIdx {
            var cursor = bIdx + 11
            let limit = eIdx - 6 // 6-digit size precedes LYRICS200
            while cursor + 8 <= limit {
                let fid = String(decoding: bytes[cursor..<(cursor + 3)], as: UTF8.self)
                let lenStr = String(decoding: bytes[(cursor + 3)..<(cursor + 8)], as: UTF8.self)
                guard let fLen = Int(lenStr), fLen >= 0, cursor + 8 + fLen <= eIdx else { break }
                tags.append("L3:\(fid)")
                if fid == "LYR" {
                    let val = decodeSmartText(Array(bytes[(cursor + 8)..<(cursor + 8 + fLen)]))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty, !found.contains(val) { found.append(val) }
                }
                cursor += 8 + fLen
            }
        }

        // 3. Trailing ID3v2 chunk (e.g. WAV/AIFF "id3 " chunk or appended ID3v2)
        for v: UInt8 in [3, 4] {
            if let idx = lastIndexOf([0x49, 0x44, 0x33, v, 0x00], in: bytes), idx > 0 {
                let (res, _) = parseID3v2(Array(bytes[idx...]))
                tags += Array(res.tags.prefix(6)).map { "尾ID3:\($0)" }
                if case let .found(text) = res.step, !found.contains(text) {
                    found.append(text)
                }
            }
        }

        return (found.isEmpty ? nil : found.joined(separator: "\n"), tags)
    }

    // MARK: - Text & Encoding Helpers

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
        findNullTerminator(payload: bytes, from: start, encoding: encoding)
    }

    private static func findNullTerminator(payload bytes: [UInt8], from start: Int, encoding: UInt8) -> Int {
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
            return decodeSmartText(bytes)
        case 1:
            if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
                return String(data: Data(bytes.dropFirst(2)), encoding: .utf16LittleEndian) ?? ""
            } else if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
                return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) ?? ""
            }
            // Rescue UTF-8 text mistagged as encoding=1 without BOM (real UTF-16 with ASCII brackets/newlines always has 0x00 bytes).
            if !bytes.contains(0x00), let utf8 = String(data: data, encoding: .utf8) {
                return utf8
            }
            let fallback: String.Encoding = hintBigEndian ? .utf16BigEndian : .utf16LittleEndian
            return String(data: data, encoding: fallback) ?? ""
        case 2:
            if !bytes.contains(0x00), let utf8 = String(data: data, encoding: .utf8) {
                return utf8
            }
            return String(data: data, encoding: .utf16BigEndian) ?? ""
        default:
            return decodeSmartText(bytes)
        }
    }

    private static func decodeSmartText(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return String(data: Data(bytes.dropFirst(2)), encoding: .utf16LittleEndian) ?? ""
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) ?? ""
        }
        let data = Data(bytes)
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        if let gb = String(data: data, encoding: gbEncoding), containsCJKOrKana(gb) { return gb }
        if let sjis = String(data: data, encoding: .shiftJIS), containsCJKOrKana(sjis) { return sjis }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func containsCJKOrKana(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
        }
    }

    private static func looksLikeTimedLRC(_ text: String) -> Bool {
        guard text.count >= 10,
              let regex = try? NSRegularExpression(pattern: "\\[[0-9]{1,2}:[0-9]{2}(?:[\\.:][0-9]{1,3})?\\]") else {
            return false
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, range: nsRange) >= 2
    }

    private static func lastIndexOf(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        var i = haystack.count - needle.count
        while i >= 0 {
            var match = true
            for j in 0..<needle.count where haystack[i + j] != needle[j] {
                match = false
                break
            }
            if match { return i }
            i -= 1
        }
        return nil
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

    // MARK: - Binary & HTTP Range Helpers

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

    private struct RangeResponse {
        var data: Data
        var statusCode: Int
        var totalLength: Int?
    }

    private static func fetchRange(url: URL, start: Int, length: Int, session: URLSession) async -> RangeResponse? {
        guard start >= 0, length > 0 else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 15
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        var total: Int?
        if http.statusCode == 200 {
            total = data.count
        } else if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                  let slash = contentRange.lastIndex(of: "/") {
            let tail = contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            total = Int(tail)
        }
        return RangeResponse(data: data, statusCode: http.statusCode, totalLength: total)
    }

    private static func fetchViaAVAsset(url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        if let raw = try? await asset.load(.lyrics) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let items = try? await asset.load(.metadata),
           let hit = await firstLyricMetadata(in: items) {
            return hit
        }
        return nil
    }

    private static func firstLyricMetadata(in items: [AVMetadataItem]) async -> String? {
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
        return nil
    }
}
