import Foundation
import Testing
@testable import RhineKit

@Suite struct LyricsParserTests {
    @Test func parsesMultiStampLinesSortedWithOffset() {
        let lines = LyricsParser.parse("[ti:Song]\n[offset:500]\n[00:12.50][01:02.00]副歌\n[00:05.1]第一句\n\n[00:20:30]旧格式")
        #expect(lines.map(\.text) == ["第一句", "副歌", "旧格式", "副歌"])
        let times = lines.compactMap(\.time)
        for (a, b) in zip(times, [4.6, 12.0, 19.8, 61.5]) { #expect(abs(a - b) < 1e-9) }
    }

    @Test func plainTextFallsBackToUntimedLines() {
        let lines = LyricsParser.parse("hello\r\n\r\nworld\n")
        #expect(lines == [LyricLine(time: nil, text: "hello"), LyricLine(time: nil, text: "world")])
    }

    @Test func activeIndexUsesLastStartedLine() {
        let lines = LyricsParser.parse("[00:01.00]a\n[00:03.00]b\n[00:05.00]c")
        #expect(LyricsParser.activeIndex(lines, at: 0.5) == nil)
        #expect(LyricsParser.activeIndex(lines, at: 1.0) == 0)
        #expect(LyricsParser.activeIndex(lines, at: 4.9) == 1)
        #expect(LyricsParser.activeIndex(lines, at: 99) == 2)
    }

    @Test func tokenMatchesSubsonicSpecExample() {
        // From the Subsonic API docs: password "sesame", salt "c19b2d".
        #expect(SubsonicClient.token(password: "sesame", salt: "c19b2d") == "26719a1196d2a940705a59634eb18eab")
    }

    @Test func cleansHtmlAndLastFmFooterFromAlbumNotes() {
        let raw = "Recorded in &quot;Studio A&quot; &amp; mastered on tape.<br><br><p>Limited pressing.</p> <a target=\"_blank\" href=\"https://www.last.fm/music/Test\">Read more on Last.fm</a>."
        #expect(AlbumInfo.cleanNotes(raw) == "Recorded in \"Studio A\" & mastered on tape.\n\nLimited pressing.")
        #expect(AlbumInfo.cleanNotes("   <br/>  ") == nil)
    }

    @Test func pairsBilingualSameTimestampLinesAndStructuredStreams() {
        let lrc = "[00:12.40]ちっちゃな私でも\n[00:12.40]哪怕是小小的我\n[00:16.00]前を向いて\n[00:16.00]"
        let parsed = LyricsParser.parse(lrc)
        #expect(parsed == [
            LyricLine(time: 12.4, text: "ちっちゃな私でも", secondary: "哪怕是小小的我"),
            LyricLine(time: 16.0, text: "前を向いて", secondary: nil),
        ])

        let structured = [
            StructuredLyric(lang: "zho", synced: true, offset: 0, line: [
                .init(start: 12400, value: "哪怕是小小的我"),
            ]),
            StructuredLyric(lang: "jpn", synced: true, offset: 0, line: [
                .init(start: 12400, value: "ちっちゃな私でも"),
                .init(start: 16000, value: "前を向いて"),
            ]),
        ]
        let fromOS = LyricsParser.fromStructured(structured)
        #expect(fromOS == parsed)
    }

    @Test func stripsSubtitleAndMultiArtistForLegacyLookup() {
        #expect(LyricsParser.titleCandidates(for: "ちっちゃな私（小小的我）") == ["ちっちゃな私（小小的我）", "ちっちゃな私"])
        #expect(LyricsParser.artistCandidates(for: "藤田ことね (CV. 飯田ヒカル) / 初星学園").contains("藤田ことね"))
    }

    @Test func extractsEmbeddedLyricsFromFLACAndID3v2() {
        // Minimal FLAC stream: "fLaC" + last VORBIS_COMMENT block (type 0x84)
        var vc: [UInt8] = [4, 0, 0, 0] + Array("test".utf8) + [1, 0, 0, 0]
        let comment = Array("LYRICS=[00:05.00]ちっちゃな私".utf8)
        let len = UInt32(comment.count)
        vc += [UInt8(len & 0xFF), UInt8((len >> 8) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 24) & 0xFF)] + comment
        let flacHeader: [UInt8] = [0x66, 0x4C, 0x61, 0x43, 0x84, 0x00, 0x00, UInt8(vc.count)]
        #expect(EmbeddedLyrics.extract(from: Data(flacHeader + vc)) == .found("[00:05.00]ちっちゃな私"))

        // Minimal ID3v2.3 tag with UTF-16LE BOM USLT frame in language "jpn"
        let lyricUTF16 = Array("[00:08.00]小小的我".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let usltPayload: [UInt8] = [0x01, 0x6A, 0x70, 0x6E, 0xFF, 0xFE, 0x00, 0x00, 0xFF, 0xFE] + lyricUTF16
        let fSize = usltPayload.count
        let frameHeader: [UInt8] = Array("USLT".utf8) + [0, 0, UInt8((fSize >> 8) & 0xFF), UInt8(fSize & 0xFF), 0, 0]
        let total = frameHeader.count + fSize
        let id3Header: [UInt8] = [0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, UInt8((total >> 7) & 0x7F), UInt8(total & 0x7F)]
        #expect(EmbeddedLyrics.extract(from: Data(id3Header + frameHeader + usltPayload)) == .found("[00:08.00]小小的我"))
    }

    @Test func extractsNonSynchsafeID3v24AndAPEv2TailLyrics() {
        // ID3v2.4 with non-synchsafe 300-byte APIC frame (0x00, 0x00, 0x01, 0x2C: all bytes < 0x80!)
        // followed by a USLT frame using a single-byte 0x00 descriptor before UTF-16LE BOM.
        let apicPayload = [UInt8](repeating: 0xAB, count: 300)
        var apicHeader = Array("APIC".utf8)
        apicHeader.append(contentsOf: [0x00, 0x00, 0x01, 0x2C, 0x00, 0x00] as [UInt8])

        var lyricUTF16: [UInt8] = []
        for unit in "[00:10.00]秋绘翻唱".utf16 {
            lyricUTF16.append(UInt8(unit & 0xFF))
            lyricUTF16.append(UInt8(unit >> 8))
        }
        var usltPayload: [UInt8] = [0x01, 0x58, 0x58, 0x58, 0x00, 0xFF, 0xFE]
        usltPayload.append(contentsOf: lyricUTF16)

        let uSize = usltPayload.count
        var usltHeader = Array("USLT".utf8)
        usltHeader.append(contentsOf: [0, 0, UInt8((uSize >> 7) & 0x7F), UInt8(uSize & 0x7F), 0, 0] as [UInt8])

        var fullV24: [UInt8] = []
        let bCount = apicHeader.count + apicPayload.count + usltHeader.count + usltPayload.count
        fullV24.append(contentsOf: [
            0x49, 0x44, 0x33, 0x04, 0x00, 0x00,
            UInt8((bCount >> 21) & 0x7F), UInt8((bCount >> 14) & 0x7F), UInt8((bCount >> 7) & 0x7F), UInt8(bCount & 0x7F),
        ] as [UInt8])
        fullV24.append(contentsOf: apicHeader)
        fullV24.append(contentsOf: apicPayload)
        fullV24.append(contentsOf: usltHeader)
        fullV24.append(contentsOf: usltPayload)
        #expect(EmbeddedLyrics.extract(from: Data(fullV24)) == .found("[00:10.00]秋绘翻唱"))

        // APEv2 footer at EOF of an MP3 frame stream
        let val = Array("[00:15.00]尾部APE歌词".utf8)
        let vLen = UInt32(val.count)
        var item: [UInt8] = [UInt8(vLen & 0xFF), UInt8((vLen >> 8) & 0xFF), 0, 0, 0, 0, 0, 0]
        item.append(contentsOf: Array("Lyrics".utf8))
        item.append(0)
        item.append(contentsOf: val)

        let tSize = UInt32(item.count + 32)
        var fakeMP3: [UInt8] = [0xFF, 0xFB, 0x90, 0x64]
        fakeMP3.append(contentsOf: [UInt8](repeating: 0x55, count: 64))
        fakeMP3.append(contentsOf: item)
        fakeMP3.append(contentsOf: Array("APETAGEX".utf8))
        fakeMP3.append(contentsOf: [0xD0, 0x07, 0x00, 0x00] as [UInt8])
        fakeMP3.append(contentsOf: [UInt8(tSize & 0xFF), UInt8((tSize >> 8) & 0xFF), 0, 0] as [UInt8])
        fakeMP3.append(contentsOf: [1, 0, 0, 0, 0, 0, 0, 0] as [UInt8])
        fakeMP3.append(contentsOf: [UInt8](repeating: 0, count: 8))
        #expect(EmbeddedLyrics.extract(from: Data(fakeMP3)) == .found("[00:15.00]尾部APE歌词"))
    }

    @Test func splitsMultilingualTitlesWhilePreservingEditionTags() {
        let jpCn = splitBilingualTitle("ちっちゃな私（小小的我）")
        #expect(jpCn.main == "ちっちゃな私")
        #expect(jpCn.translation == "小小的我")

        let jpCnMixed = splitBilingualTitle("夜に駆ける (向夜晚奔去）")
        #expect(jpCnMixed.main == "夜に駆ける")
        #expect(jpCnMixed.translation == "向夜晚奔去")

        let enCn = splitBilingualTitle("Fly Me to the Moon（带我飞向月球）")
        #expect(enCn.main == "Fly Me to the Moon")
        #expect(enCn.translation == "带我飞向月球")

        let cnEn = splitBilingualTitle("万物不如你 (Nothing Compares)")
        #expect(cnEn.main == "万物不如你")
        #expect(cnEn.translation == "Nothing Compares")

        #expect(splitBilingualTitle("ちっちゃな私（伴奏）").translation == nil)
        #expect(splitBilingualTitle("晴天 (Live)").translation == nil)
        #expect(splitBilingualTitle("ちっちゃな私 (inst.)").translation == nil)
        #expect(splitBilingualTitle("歌名 (CV. 飯田ヒカル)").translation == nil)
    }
}
