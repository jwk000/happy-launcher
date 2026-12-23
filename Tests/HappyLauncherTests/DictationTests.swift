import AppKit
import AVFoundation
import XCTest
@testable import HappyLauncher

final class DictationTests: XCTestCase {
    func testLiveDraftReplacesOnlyUnconfirmedTail() {
        var draft = DictationDraft()
        XCTAssertEqual(draft.update("今天下", final: false), "今天下")
        XCTAssertEqual(draft.update("今天下午三点 。", final: true), "今天下午三点。")
        XCTAssertEqual(draft.update("带上电", final: false), "今天下午三点。带上电")
        XCTAssertEqual(draft.update("带上电脑。", final: true), "今天下午三点。带上电脑。")
        XCTAssertEqual(draft.update("", final: false), "今天下午三点。带上电脑。")
    }

    func testRecordingFeedsPreviewAndFinalFileAndRejectsLateBuffers() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        input.frameLength = 4800
        for channel in 0..<2 {
            let samples = try XCTUnwrap(input.floatChannelData?[channel])
            for index in 0..<4800 { samples[index] = Float(index % 200) / 400 - 0.25 }
        }
        let received = expectation(description: "PCM preview buffers")
        received.expectedFulfillmentCount = 10
        received.assertForOverFulfill = true
        let recorder = try DictationRecorder(input: format, url: url) { pcm in
            XCTAssertEqual(pcm.format.sampleRate, 16000)
            XCTAssertEqual(pcm.format.commonFormat, .pcmFormatInt16)
            XCTAssertEqual(pcm.format.channelCount, 1)
            XCTAssertGreaterThan(pcm.frameLength, 0)
            received.fulfill()
        }
        for _ in 0..<10 { recorder.append(input) }
        recorder.close()
        recorder.append(input)
        wait(for: [received], timeout: 1)
        XCTAssertFalse(recorder.metrics.failed)
        XCTAssertGreaterThan(recorder.metrics.level, 0)
        XCTAssertEqual(recorder.metrics.duration, 1, accuracy: 0.025)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 1, accuracy: 0.05)
    }

    func testDictationRequestContainsOnlyAudio() throws {
        let audio = Data([0, 0xFF, 0x31, 0xA0])
        let request = CodexTranscription.makeRequest(audio: audio, token: "test-token")
        XCTAssertEqual(request.url?.absoluteString, "https://chatgpt.com/backend-api/transcribe")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        let content = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try XCTUnwrap(content.components(separatedBy: "boundary=").last)
        let first = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n"
        XCTAssertEqual(request.httpBody, Data(first.utf8) + audio + Data("\r\n--\(boundary)--\r\n".utf8))
    }

    func testResponseRequiresSuccessfulNonemptyText() throws {
        let valid = Data(#"{"text":"  你好，HappyLauncher。\n"}"#.utf8)
        XCTAssertEqual(try CodexTranscription.transcript(valid, status: 200), "你好，HappyLauncher。")
        for code in [302, 401, 403, 429, 503] {
            XCTAssertThrowsError(try CodexTranscription.transcript(valid, status: code))
        }
        for response in ["", "{}", #"{"text":"  "}"#] {
            XCTAssertThrowsError(try CodexTranscription.transcript(Data(response.utf8), status: 200))
        }
    }

    @MainActor func testRetryCopiesOnceAndMarksInternalClipboard() async throws {
        actor Stub {
            var calls: [Data] = []
            func convert(_ audio: Data) throws -> String {
                calls.append(audio)
                if calls.count == 1 { throw WorkspaceError.message("网络不可用") }
                return "测试结果"
            }
        }
        let stub = Stub()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("原文", forType: .string)
        let session = Dictation(pasteboard: board, transcribe: { try await stub.convert($0) })
        let data = Data([1, 2])
        session.submit(data)
        session.confirmUpload()
        for _ in 0..<100 where session.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(session.phase, .failed("网络不可用"))
        XCTAssertEqual(board.string(forType: .string), "原文")
        XCTAssertTrue(session.canRetry)
        session.retry()
        session.retry()
        XCTAssertEqual(session.phase, .awaitingUpload)
        session.confirmUpload()
        session.confirmUpload()
        for _ in 0..<100 where session.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        let calls = await stub.calls
        XCTAssertEqual(calls, [data, data])
        XCTAssertEqual(session.phase, .finished)
        XCTAssertFalse(session.canRetry)
        XCTAssertTrue(session.copied)
        XCTAssertEqual(board.string(forType: .string), "测试结果")
        XCTAssertEqual(board.string(forType: WorkspaceStore.ownCopyType), "1")
        session.cancel()
        XCTAssertTrue(session.text.isEmpty)
    }

    @MainActor func testCancelledResponseCannotOverwriteNewText() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let session = Dictation(pasteboard: board) { data in
            if data.first == 1 {
                try? await Task.sleep(for: .milliseconds(100))
                return "过期结果"
            }
            return "新结果"
        }
        session.submit(Data([1]))
        session.confirmUpload()
        await Task.yield()
        session.cancel()
        session.submit(Data([2]))
        session.confirmUpload()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(session.text, "新结果")
        XCTAssertEqual(board.string(forType: .string), "新结果")
    }
}
