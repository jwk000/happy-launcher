import XCTest
@testable import HappyLauncher

final class NoteModeTests: XCTestCase {
    func testLegacyModesKeepOriginalSyncPayload() throws {
        XCTAssertEqual(NoteMode.allCases, [.markdown, .json, .yaml])
        for flag in [nil, false, true] as [Bool?] {
            var fields: [String: Any] = ["id": "id", "title": "旧便签", "text": "{unfinished"]
            fields["jsonMode"] = flag
            let original = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            let note = try JSONDecoder().decode(NoteDocument.self, from: original)
            XCTAssertEqual(note.mode, flag == true ? .json : .markdown)
            XCTAssertEqual(try SyncCodec.encode(note), original)
        }
    }

    @MainActor func testModeChangesPreserveSourceThroughReloadAndSync() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let id = store.createNote()
        XCTAssertEqual(store.data.notes[0].mode, .markdown)
        let source = "# 👋 计划\r\n- key: 001  # 原文\n{invalid"
        store.update { $0.notes[0].text = source }
        for mode in [NoteMode.json, .yaml, .markdown] {
            store.update { $0.notes[0].mode = mode }
            XCTAssertTrue(store.flush())
            let reopened = WorkspaceStore(directory: root)
            XCTAssertEqual(reopened.data.notes[0].mode, mode)
            XCTAssertEqual(reopened.data.notes[0].text.utf8.elementsEqual(source.utf8), true)
            let key = "note:" + id
            let payload = try XCTUnwrap(SyncCodec.objects(reopened.data)[key])
            let revision = SyncRevision.make(key: key, parents: [], author: "peer", payload: payload)
            var receiver = WorkspaceData()
            try SyncCodec.apply(revision, to: &receiver)
            XCTAssertEqual(receiver.notes, store.data.notes)
        }
    }

    func testHighlightRangesReferToOriginalSource() {
        func tokens(_ source: String, _ mode: NoteMode) -> [String] {
            NoteHighlighting(source, mode: mode).spans.map { (source as NSString).substring(with: $0.range) }
        }
        let yaml = "项目😀:\r\n  - 名字: \"a # b\" # 说明\n    enabled: true\n    count: -12.5"
        XCTAssertEqual(tokens(yaml, .yaml), ["项目😀", "名字", "\"a # b\"", "# 说明", "enabled", "true", "count", "-12.5"])
        XCTAssertEqual(tokens("# 计划😀\n- **本周** `foo`", .markdown), ["# 计划😀", "-", "**本周**", "`foo`"])
        XCTAssertEqual(tokens("{\"x\":true}", .json), ["\"x\"", "true"])
        let large = String(repeating: "#", count: JSONDocument.maximumLength + 1)
        for mode in NoteMode.allCases {
            XCTAssertTrue(NoteHighlighting(large, mode: mode).spans.isEmpty)
        }
    }

    func testMarkdownPreviewPreservesBlockStructure() {
        let text = "# 标题\n\n**内容** 和 `code`\n\n- 甲\n- 乙\n\n1. 一\n2. 二"
        let blocks = MarkdownPreview.parse(text)
        XCTAssertEqual(blocks.count, 1)
        guard case .text(let rendered) = blocks.first else { return XCTFail("Expected ordinary Markdown") }
        XCTAssertEqual(String(rendered.characters), "标题\n\n内容 和 code\n• 甲\n• 乙\n1. 一\n2. 二")
    }
}
