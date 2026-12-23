import AppKit
import XCTest
@testable import HappyLauncher

final class DictationPasteTests: XCTestCase {
    @MainActor func testDefaultOnPreferencePersistsAndDisablingDropsTarget() throws {
        let domain = "Paste-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var captures = 0
        let paste = DictationPaste(defaults: prefs, trusted: { true }, capture: {
            captures += 1
            return .init(isFocused: { true }, paste: { XCTFail("Disabled during recording"); return false })
        })
        XCTAssertTrue(paste.enabled)
        paste.prepare()
        paste.enabled = false
        XCTAssertFalse(DictationPaste(defaults: prefs).enabled)
        paste.enabled = true
        XCTAssertEqual(paste.finish(pasteboard: board, text: "result"), .manual)
        paste.enabled = false
        paste.prepare()
        XCTAssertEqual(captures, 1)
    }

    @MainActor func testPasteOnlyOnSuccessfulFinalResultAndNeverOnRecopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let domain = "Paste-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        var sends = 0
        let paste = DictationPaste(defaults: prefs, trusted: { true }, capture: {
            .init(isFocused: { true }, paste: {
                XCTAssertEqual(board.string(forType: .string), "最终结果")
                sends += 1
                return true
            })
        })
        let voice = Dictation(pasteboard: board, autoPaste: paste) { data in
            if data.first == 0 { throw WorkspaceError.message("网络中断") }
            return "最终结果"
        }
        paste.prepare()
        voice.submit(Data([0]))
        voice.confirmUpload()
        for _ in 0..<100 where voice.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(sends, 0)
        voice.cancel()
        voice.submit(Data([1]))
        voice.confirmUpload()
        for _ in 0..<100 where voice.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(sends, 0)
        paste.prepare()
        voice.submit(Data([1]))
        voice.confirmUpload()
        for _ in 0..<100 where voice.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(voice.pasteOutcome, .sent)
        voice.copy()
        XCTAssertEqual(voice.pasteOutcome, .manual)
        XCTAssertEqual(sends, 1)
    }

    @MainActor func testNoPasteOnPermissionFocusOrClipboardChange() throws {
        let domain = "Paste-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var trusted = false
        var focused = false
        let paste = DictationPaste(defaults: prefs, trusted: { trusted }, capture: {
            .init(isFocused: { focused }, paste: { XCTFail("Unverified target or clipboard"); return false })
        })
        paste.prepare()
        XCTAssertEqual(paste.finish(pasteboard: board, text: "result"), .needsPermission)
        trusted = true
        paste.prepare()
        trusted = false
        XCTAssertEqual(paste.finish(pasteboard: board, text: "result"), .needsPermission)
        trusted = true
        paste.prepare()
        XCTAssertEqual(paste.finish(pasteboard: board, text: "result"), .focusChanged)
        focused = true
        paste.prepare()
        board.setString("someone else's text", forType: .string)
        XCTAssertEqual(paste.finish(pasteboard: board, text: "result"), .clipboardChanged)
    }
}
