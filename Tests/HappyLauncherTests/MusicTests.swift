import AVFoundation
import XCTest
@testable import HappyLauncher

final class MusicTests: XCTestCase {
    func testLRCMultipleTimestampsTranslationAndOffset() throws {
        let lyrics = try MusicLyrics.parse("""
        [ar:Demo]
        [00:03.125][00:08.2]第二行
        [00:01]第一行
        [00:01.00]First line
        [00:05.000]
        [offset:+200]
        """)
        XCTAssertEqual(lyrics.lines.map(\.text), ["第一行\nFirst line", "第二行", "", "第二行"])
        XCTAssertEqual(lyrics.lines[1].start, 2.925, accuracy: 0.0001)
        XCTAssertNil(lyrics.index(at: 0.79))
        XCTAssertEqual(lyrics.index(at: 0.8), 0)
        XCTAssertNil(lyrics.index(at: 5))
        XCTAssertEqual(lyrics.index(at: 8.01), 3)
        let output = lyrics.render(.lrc, duration: 10)
        XCTAssertEqual(try MusicLyrics.parse(output).render(.lrc, duration: 10), output)
    }

    func testSRTGapsAndRoundTrip() throws {
        let source = "\u{feff}1\r\n00:00:03,800 --> 00:00:06,000\r\n第一行\r\n翻译\r\n\r\n2\r\n01:02:03,004 --> 01:02:05,005\r\n第二行\r\n"
        let lyrics = try MusicLyrics.parse(source)
        XCTAssertEqual(lyrics.index(at: 3.8), 0)
        XCTAssertNil(lyrics.index(at: 6))
        XCTAssertEqual(lyrics.index(at: 3724), 1)
        XCTAssertEqual(try MusicLyrics.parse(lyrics.render(.srt, duration: 3800)), lyrics)
        let lrc = try MusicLyrics.parse(lyrics.render(.lrc, duration: 3800))
        XCTAssertNil(lrc.index(at: 6))
        XCTAssertEqual(lrc.lines[0].text, "第一行\n翻译")
        XCTAssertEqual(lrc.render(.srt, duration: 3800), lyrics.render(.srt, duration: 3800))
    }

    func testRejectsInvalidAndSupportsLocalFile() throws {
        for invalid in ["", "[ti:Test]", "[00:nan]a", "00:00:01,000 --> 00:00:00,500\nfoo"] {
            XCTAssertThrowsError(try MusicLyrics.parse(invalid))
        }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".lrc")
        defer { try? FileManager.default.removeItem(at: path) }
        try "[00:03.020]测试".write(to: path, atomically: true, encoding: .utf16)
        let file = try MusicLyrics.read(path)
        XCTAssertEqual(file.render(.srt, duration: 8), "1\n00:00:03,020 --> 00:00:08,000\n测试\n\n")
    }

    @MainActor func testSpectrumRespondsToPCMAndSilence() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        buffer.frameLength = 2048
        let fft = MusicSpectrum()
        for i in 0..<2048 { samples[i] = 0 }
        fft.capture(buffer)
        XCTAssertTrue(fft.levels(sampleRate: 44100).allSatisfy { $0 == 0 })
        samples[1024] = 1
        fft.capture(buffer)
        XCTAssertTrue(fft.levels(sampleRate: 44100).allSatisfy { $0 > 0 && $0 <= 1 })
    }
}
