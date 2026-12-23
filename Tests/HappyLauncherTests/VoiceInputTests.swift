import AppKit
import SwiftUI
import XCTest
@testable import HappyLauncher

final class VoiceInputTests: XCTestCase {
    @MainActor func testDraftReplacesOnlySelectionAndCancelRestoresIt() throws {
        let view = NoteTextView()
        view.string = "甲🍎今天乙"
        let selection = NSRange(location: 3, length: 2)
        view.setSelectedRange(selection)
        let edit = try XCTUnwrap(VoiceEdit(view))
        XCTAssertTrue(edit.preview("明"))
        XCTAssertTrue(edit.preview("明天开会"))
        XCTAssertEqual(view.string, "甲🍎明天开会乙")
        XCTAssertTrue(edit.finish(nil))
        XCTAssertEqual(view.string, "甲🍎今天乙")
        XCTAssertEqual(view.selectedRange(), selection)
    }

    @MainActor func testDraftCannotOverwriteExternalUpdateOrReadOnlyEditor() throws {
        let view = NoteTextView()
        view.string = "原文"
        view.setSelectedRange(NSRange(location: 1, length: 0))
        let edit = try XCTUnwrap(VoiceEdit(view))
        XCTAssertTrue(edit.preview("插入"))
        XCTAssertEqual(view.string, "原插入文")
        view.string = "其他窗口修改"
        XCTAssertFalse(edit.finish("迟到的转写"))
        XCTAssertEqual(view.string, "其他窗口修改")
        view.isEditable = false
        XCTAssertNil(VoiceEdit(view))
        view.isEditable = true
        XCTAssertNil(VoiceEdit(view, field: NSSecureTextField()))
    }

    @MainActor func testInlineResultBypassesClipboardAndCommands() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("保留", forType: .string)
        let session = Dictation(pasteboard: board, transcribe: { _ in "插入" })
        session.inlineInput = true
        session.onCommand = { _ in XCTFail("普通语音输入不能执行指令") }
        session.submit(Data([1]))
        for _ in 0..<100 where session.phase == .transcribing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(session.phase, .finished)
        XCTAssertEqual(session.text, "插入")
        XCTAssertFalse(session.copied)
        XCTAssertEqual(board.string(forType: .string), "保留")
    }

    @MainActor private func anchors(_ view: NSView) -> [VoiceAnchor] {
        if let anchor = view as? VoiceAnchor { return [anchor] }
        var result = [VoiceAnchor]()
        for child in view.subviews { result += anchors(child) }
        return result
    }

    @MainActor func testNoteMicrophoneIsCenteredBelowEditorAndReceivesStopClicks() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WorkspaceStore(directory: directory)
        let id = store.createNote()
        for (width, compact, floating) in [(390, true, true), (320, true, false), (680, false, false)] {
            let window = NSWindow(contentRect: NSRect(x: -4000, y: -3000, width: width, height: 280),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            defer { window.orderOut(nil) }
            let editor = NoteEditor(id: id, store: store, compact: compact, copy: { _ in },
                                    newNote: floating ? {} : nil)
            let host = NSHostingView(rootView: editor.padding(14))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let fields = anchors(host)
            XCTAssertEqual(fields.count, 1)
            let anchor = try XCTUnwrap(fields.first)
            let button = anchor.button.convert(anchor.button.bounds, to: nil)
            let body = anchor.convert(anchor.bounds, to: nil)
            XCTAssertEqual(button.midX, host.convert(host.bounds, to: nil).midX, accuracy: 1)
            XCTAssertLessThan(button.maxY, body.minY)
            XCTAssertTrue(try XCTUnwrap(anchor.focus()) is NoteTextView)
            func click(_ rect: NSRect) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: rect.midX, y: rect.midY),
                                                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            XCTAssertTrue(anchor.containsButton(try click(button)))
            XCTAssertFalse(anchor.containsButton(try click(body)))
        }
    }

    @MainActor func testRegisteredFieldsPreserveSelectionAndRouteToOneEditor() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -3000, width: 400, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let form = VoiceTestForm()
        window.contentView = NSHostingView(rootView: form)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        let fields = anchors(try XCTUnwrap(window.contentView)).sorted {
            $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
        }
        XCTAssertEqual(fields.count, 4)
        let session = Dictation(transcribe: { _ in "完成" })
        let input = VoiceInput(session: session)
        defer { input.cancel() }
        for (index, anchor) in fields.enumerated() {
            let view = try XCTUnwrap(anchor.focus())
            XCTAssertTrue(VoiceAnchor.focused(in: window.contentView, editor: view) === anchor)
            view.setSelectedRange(NSRange(location: 1, length: 0))
            XCTAssertTrue(input.attach(to: anchor))
            session.onDraft?("草稿")
            XCTAssertEqual(view.string, "前草稿后")
            XCTAssertEqual(form.data.values[index], "前后")
            session.submit(Data([1]))
            for _ in 0..<100 where input.active { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(input.active)
            XCTAssertEqual(form.data.values[index], "前完成后")
            XCTAssertEqual(view.selectedRange().location, 3)
        }
        XCTAssertEqual(form.data.values, Array(repeating: "前完成后", count: 4))
        let note = try XCTUnwrap(form.actions.textView)
        note.undoManager?.undo()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(form.data.values[3], "前后")
        XCTAssertTrue(input.attach(to: try XCTUnwrap(fields.last)))
        session.onDraft?("撤销")
        session.submit(Data([2]))
        input.cancel()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(form.data.values[3], "前后")
        XCTAssertEqual(note.string, "前后")
    }
}

@MainActor @Observable private final class VoiceTestData {
    var values = Array(repeating: "前后", count: 4)
}

private struct VoiceTestForm: View {
    @Bindable var data = VoiceTestData()
    let actions = NoteEditorActions()
    @State private var noteAnchor = VoiceAnchor()
    var body: some View {
        VStack {
            VoiceTextField("标题", text: $data.values[0])
            VoiceTextField("多行", text: $data.values[1], axis: .vertical).lineLimit(2...4)
            VoiceTextEditor(text: $data.values[2])
            NativeNoteEditor(text: $data.values[3], mode: nil, actions: actions)
                .background(VoiceMarker(view: noteAnchor).allowsHitTesting(false))
            VoiceInputButton(anchor: noteAnchor)
        }
    }
}
