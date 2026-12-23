import AppKit
import XCTest
@testable import HappyLauncher

final class WorkspaceTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncherTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCommandMigrationPreservesEditsAndImportsOnce() throws {
        let root = try directory(), legacy = root.appendingPathComponent("commands.json")
        let content = Data(#"{"commands":[{"id":"legacy","name":"原命令","script":"echo hello","environment":{"FOO":"value"}}]}"#.utf8)
        try content.write(to: legacy)
        let db = try WorkspaceDatabase(directory: root)
        var result = try XCTUnwrap(db.load())
        XCTAssertEqual(result.syncedCommands?.first?.environment?["FOO"], "value")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertEqual(try db.vault.get("archive/import/0"), content)
        result.syncedCommands?[0].name = "新版修改"
        try db.save(result)
        XCTAssertEqual(try WorkspaceDatabase(directory: root).load()?.syncedCommands?.first?.name, "新版修改")
    }

    func testInvalidLegacyConfigPreservedOnFailure() throws {
        let root = try directory(), legacy = root.appendingPathComponent("commands.json")
        try Data("invalid json".utf8).write(to: legacy)
        XCTAssertThrowsError(try WorkspaceDatabase(directory: root))
        XCTAssertEqual(try Data(contentsOf: legacy), Data("invalid json".utf8))
    }

    @MainActor func testSharedNotesUnpinAndReload() throws {
        let root = try directory()
        let store = WorkspaceStore(directory: root)
        let id = store.createNote()
        let space = store.activeWorkspace
        let card = store.pin(kind: "note", sourceID: id, workspaceID: space.id, group: space.groups[0], size: .large)
        XCTAssertEqual(store.pin(kind: "note", sourceID: id, workspaceID: space.id, group: space.groups[0], size: .large), card)
        XCTAssertEqual(store.data.cards.count, 1)
        store.update { $0.notes[0].text = "共享正文\n第二行" }
        XCTAssertTrue(store.flush())
        let reloaded = WorkspaceStore(directory: root)
        XCTAssertEqual(reloaded.data.notes.first?.text, "共享正文\n第二行")
        XCTAssertEqual(reloaded.data.cards.first?.sourceID, id)
        reloaded.unpin(card)
        XCTAssertEqual(reloaded.data.notes.count, 1)
        XCTAssertEqual(reloaded.data.cards.count, 0)
        XCTAssertTrue(reloaded.flush())
    }

    @MainActor func testClearingClipboardKeepsPinnedContent() throws {
        let store = WorkspaceStore(directory: try directory())
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("保留内容", forType: .string)
        let id = try XCTUnwrap(store.captureClipboard(pasteboard))
        let space = store.activeWorkspace
        store.pin(kind: "clip", sourceID: id, workspaceID: space.id, group: space.groups[0], size: .medium)
        pasteboard.clearContents()
        pasteboard.setString("临时内容", forType: .string)
        _ = store.captureClipboard(pasteboard)
        store.clearClipboardHistory()
        XCTAssertEqual(store.data.clips.map(\.id), [id])
        XCTAssertEqual(store.data.clips.first?.text, "保留内容")
        XCTAssertTrue(store.flush())
    }

    @MainActor func testUnsupportedSchemaIsReadOnlyAndNotOverwritten() throws {
        let root = try directory()
        let db = try WorkspaceDatabase(directory: root)
        var value = WorkspaceData()
        value.version = 99
        try db.save(value)
        let store = WorkspaceStore(directory: root)
        XCTAssertTrue(store.isReadOnly)
        store.update { $0.notes.append(NoteDocument(text: "must not save")) }
        XCTAssertFalse(store.flush())
        XCTAssertThrowsError(try db.load())
    }

    @MainActor func testFavoriteRemovalDoesNotDeleteFileAndURLsAreValidated() throws {
        let root = try directory()
        let file = root.appendingPathComponent("中文 file.txt")
        try Data("hello".utf8).write(to: file)
        let store = WorkspaceStore(directory: root)
        let id = try store.addFavorite(url: file)
        XCTAssertEqual(try store.addFavorite(url: file), id)
        XCTAssertEqual(try store.data.favorites[0].resolvedURL().resolvingSymlinksInPath().path, file.resolvingSymlinksInPath().path)
        store.update { $0.favorites.removeAll() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        for value in ["javascript:alert(1)", "ftp://example.com", "https://user:password@example.com"] {
            XCTAssertThrowsError(try store.addFavorite(url: XCTUnwrap(URL(string: value))))
        }
        XCTAssertTrue(store.flush())
    }

    func testGridFitsEveryScreenWithoutOverlap() {
        for width: CGFloat? in [nil, .infinity, -.infinity, .nan, 0, -1, 1e100] {
            let finite = CardGridPacking.finiteWidth(width)
            XCTAssertTrue(finite.isFinite)
            XCTAssertGreaterThanOrEqual(finite, 144)
            XCTAssertLessThanOrEqual(finite, 16384)
        }
        let sizes: [CardSize] = [.large, .medium, .extraLarge, .medium, .medium, .large, .doubleExtraLarge, .medium]
        for columns in 1...12 {
            let packed = CardGridPacking.pack(sizes, columns: columns)
            XCTAssertEqual(packed.count, sizes.count)
            var used = Set<Int>()
            for cell in packed {
                XCTAssertLessThanOrEqual(cell.column + cell.columns, columns)
                for row in cell.row..<(cell.row + cell.rows) {
                    for column in cell.column..<(cell.column + cell.columns) {
                        XCTAssertTrue(used.insert(row * columns + column).inserted)
                    }
                }
            }
            XCTAssertEqual(packed, CardGridPacking.pack(sizes, columns: columns))
        }
    }

    @MainActor func testUnknownCardKindIsPreservedAndCommandCardsImportOnce() throws {
        let root = try directory()
        let store = WorkspaceStore(directory: root)
        let command = LauncherCommand(id: "one", name: "One", script: "true")
        store.importCommandCards([command])
        store.importCommandCards([command])
        XCTAssertEqual(store.data.cards.count, 1)
        let space = store.activeWorkspace
        store.pin(kind: "future.plugin", sourceID: "future-object", workspaceID: space.id, group: space.groups[0], size: .medium)
        XCTAssertTrue(store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root).data.cards.last?.kind, "future.plugin")
    }
}
