import AppKit
import XCTest
@testable import HappyLauncher

final class QuickTranslationTests: XCTestCase {
    @MainActor func testClipboardIsReadOnlyWhenRequested() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("你好，世界！", forType: .string)
        let desk = QuickTranslation(pasteboard: board)
        XCTAssertTrue(desk.input.isEmpty)
        XCTAssertNil(desk.request)
        desk.readClipboard()
        XCTAssertEqual(desk.input, "你好，世界！")
        XCTAssertNil(desk.request)
        desk.input = "明天见"
        desk.target = .japanese
        XCTAssertNil(desk.request)
        desk.start(on: .page)
        let first = try XCTUnwrap(desk.request)
        XCTAssertEqual(first.surface, .page)
        XCTAssertEqual(first.target, .japanese)
        desk.readClipboard(translate: true)
        let job = try XCTUnwrap(desk.request)
        XCTAssertEqual(job.surface, .panel)
        XCTAssertEqual(job.text, "你好，世界！")
        XCTAssertEqual(job.source, .chinese)
        XCTAssertEqual(job.target, .english)
        board.clearContents()
        board.setString("Hello, world!", forType: .string)
        XCTAssertEqual(desk.input, job.text)
        desk.finish(first, text: "旧结果")
        XCTAssertTrue(desk.output.isEmpty)
        desk.finish(job, text: "Hello, world!")
        XCTAssertEqual(desk.output, "Hello, world!")
        XCTAssertEqual(board.string(forType: .string), "Hello, world!")
        let count = board.changeCount
        desk.readClipboard(translate: true)
        let second = try XCTUnwrap(desk.request)
        XCTAssertEqual(second.source, .english)
        XCTAssertEqual(second.target, .chinese)
        desk.finish(second, text: "你好，世界！")
        XCTAssertEqual(count, board.changeCount)
        desk.swap()
        XCTAssertEqual(desk.source, .chinese)
        XCTAssertEqual(desk.target, .english)
        XCTAssertEqual(desk.input, "你好，世界！")
        XCTAssertTrue(desk.output.isEmpty)
        XCTAssertNil(desk.request)
    }

    @MainActor func testClipboardRejectsNonTextAndPrivateCopies() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let desk = QuickTranslation(pasteboard: board)
        desk.input = "draft"
        for type in [NSPasteboard.PasteboardType.fileURL, .init("org.nspasteboard.ConcealedType"), .string, .png] {
            board.clearContents()
            if type == .string { board.setString("  \n", forType: .string) }
            else if type == .png { board.setData(Data(), forType: type) }
            else {
                board.setString("secret", forType: .string)
                board.setString("1", forType: type)
            }
            desk.readClipboard(translate: true)
            XCTAssertNil(desk.request)
            XCTAssertFalse(desk.message.isEmpty)
            XCTAssertEqual(desk.input, "draft")
            XCTAssertTrue(desk.output.isEmpty)
        }
    }

    @MainActor func testEditingCancellingAndRetryingInvalidatePreviousResponses() throws {
        let desk = QuickTranslation()
        desk.input = "请确认 UBF DemoA 的版本"
        desk.start(on: .page)
        let request = try XCTUnwrap(desk.request)
        XCTAssertEqual(request.source, .chinese)
        desk.input += "。"
        desk.finish(request, text: "stale")
        XCTAssertTrue(desk.output.isEmpty)
        XCTAssertNil(desk.request)
        desk.target = .chinese
        desk.start(on: .page)
        XCTAssertNil(desk.request)
        XCTAssertFalse(desk.message.isEmpty)
        desk.target = .english
        desk.start(on: .page)
        let cancelled = try XCTUnwrap(desk.request)
        desk.cancel()
        desk.start(on: .page)
        let retry = try XCTUnwrap(desk.request)
        desk.finish(cancelled, text: "late")
        XCTAssertEqual(desk.request?.id, retry.id)
        desk.finish(retry, error: "下载取消")
        XCTAssertEqual(desk.message, "下载取消")
        desk.clear()
        XCTAssertTrue(desk.message.isEmpty)
        XCTAssertNil(desk.request)
        XCTAssertTrue(desk.input.isEmpty)
    }

    @MainActor func testCompanionOnlyTranslatesOnConfirmation() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let suite = "Translation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
        }
        let model = LauncherModel(directory: root)
        model.translation = QuickTranslation(pasteboard: board)
        let desktop = FloatingWindows(model: model, defaults: defaults)
        defer { desktop.close(.translation) }
        let page = try XCTUnwrap(model.registry.features.first { $0.id == .translation })
        _ = page.makePage(model)
        board.setString("明天上午十点开会。", forType: .string)
        let selection = CompanionNavigation(.voice)
        selection.scroll(deltaY: -1, precise: false, timestamp: 1)
        XCTAssertEqual(selection.selected, .translation)
        XCTAssertTrue(model.translation.input.isEmpty)
        XCTAssertNil(model.translation.request)
        desktop.openCompanionTool(selection.selected)
        let panel = try XCTUnwrap(desktop.panels[.translation])
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertEqual(model.translation.request?.text, "明天上午十点开会。")
        model.translation.cancel()
        desktop.close(.translation)
        desktop.show(.translation)
        XCTAssertNil(model.translation.request)
    }

    @MainActor func testSensitiveTextAndLargeClipboardStayOutOfTheEditor() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let desk = QuickTranslation(pasteboard: board)
        for value in ["验证码是 123456", String(repeating: "A", count: 65537)] {
            board.clearContents()
            board.setString(value, forType: .string)
            desk.readClipboard(translate: true)
            XCTAssertTrue(desk.input.isEmpty)
            XCTAssertFalse(desk.message.isEmpty)
            XCTAssertNil(desk.request)
        }
    }

    @MainActor func testExpandMovesInFlightRequestAndKeepsFinishedTranslation() throws {
        let desk = QuickTranslation()
        desk.input = "你好。"
        desk.start(on: .panel)
        let panelJob = try XCTUnwrap(desk.request)
        desk.expand()
        let pageJob = try XCTUnwrap(desk.request)
        XCTAssertEqual(pageJob.surface, .page)
        XCTAssertEqual(panelJob.id, pageJob.id, "Expanding must not submit the same text twice")
        XCTAssertTrue(desk.output.isEmpty)
        desk.finish(pageJob, text: "Hello.", offline: true)
        desk.expand()
        XCTAssertEqual(desk.output, "Hello.")
        XCTAssertTrue(desk.usedOfflineModel)
        XCTAssertNil(desk.request)
        XCTAssertEqual(TranslationLanguage.detect("這是繁體中文。"), .traditional)
        XCTAssertEqual(TranslationLanguage.detect("日本語のテスト。"), .japanese)
        XCTAssertEqual(TranslationLanguage.detect("안녕하세요"), .korean)
    }

    @MainActor func testOptionalModelsBothDirections() async throws {
        guard ProcessInfo.processInfo.environment["HAPPY_TEST_TRANSLATION"] == "1" else {
            throw XCTSkip("Set HAPPY_TEST_TRANSLATION=1 after installing the optional offline models")
        }
        let desk = QuickTranslation()
        for (text, expected) in [("我们明天上午十点开会。\n请帮我检查这个文件。", "tomorrow"),
                                 ("We will meet at ten tomorrow morning.\nPlease check this file.", "明天")] {
            desk.input = text
            desk.start(on: .panel)
            let engine = try XCTUnwrap(OfflineTranslation(job: try XCTUnwrap(desk.request)))
            let result = try await engine.translate(text)
            XCTAssertTrue(result.contains(expected))
            XCTAssertEqual(result.components(separatedBy: "\n").count, 2)
            XCTAssertFalse(result.contains("▁"))
        }
    }
}
