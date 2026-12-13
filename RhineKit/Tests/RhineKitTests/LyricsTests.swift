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
}
