import XCTest
@testable import HappyLauncher

@MainActor
final class ManagementControlsTests: XCTestCase {
    func testPinAndRevealUseOnlyCurrentWorkspaceAndPreserveLayout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LauncherModel(directory: root)
        let store = model.store
        let note = store.createNote(title: "已有便签", text: "保留正文")
        let other = Workspace(name: "另一个空间")
        let original = store.activeWorkspace.id
        let card = store.pin(kind: "note", sourceID: note, workspaceID: original, group: "旧分组", size: .extraLarge)
        store.update { $0.workspaces.append(other); $0.activeWorkspaceID = other.id }
        let previous = store.data.cards
        var presentations = 0
        model.presentStart = { presentations += 1 }
        model.pinOrReveal(kind: "note", sourceID: note)
        let pinned = try XCTUnwrap(model.activeCard(kind: "note", sourceID: note))
        XCTAssertEqual(pinned.workspaceID, other.id)
        XCTAssertNotEqual(pinned.id, card)
        XCTAssertEqual(pinned.size, model.registry.cards["note"]?.defaultSize)
        XCTAssertEqual(store.data.cards, previous + [pinned])
        XCTAssertEqual(model.highlightedCard, pinned.id)
        XCTAssertNil(model.pinRequest)
        XCTAssertEqual(presentations, 0)
        store.update { $0.activeWorkspaceID = original }
        model.pinOrReveal(kind: "note", sourceID: note)
        XCTAssertEqual(model.highlightedCard, card)
        XCTAssertEqual(presentations, 1)
        XCTAssertEqual(store.data.cards, previous + [pinned])
        model.requestPin(kind: "note", id: note)
        XCTAssertEqual(model.pinRequest?.sourceID, note)
        XCTAssertTrue(store.flush())
        let reopened = WorkspaceStore(directory: root)
        XCTAssertEqual(reopened.data.cards, previous + [pinned])
        XCTAssertEqual(reopened.data.notes.first?.text, "保留正文")
    }

    func testPinningHistoryRequiresExplicitRetentionButSavedClipPinsDirectly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LauncherModel(directory: root)
        let history = ClipboardEntry(title: "历史", text: "临时内容", automatic: true)
        model.store.update { $0.clips = [history] }
        let previous = model.store.data.cards
        model.pinOrReveal(kind: "clip", sourceID: history.id)
        XCTAssertEqual(model.pinRequest?.kind, "clip")
        XCTAssertEqual(model.pinRequest?.sourceID, history.id)
        model.pinRequest = nil
        XCTAssertEqual(model.store.data.clips, [history])
        XCTAssertEqual(model.store.data.cards, previous)
        let retained = try XCTUnwrap(model.store.retainClip(history.id))
        model.pinOrReveal(kind: "clip", sourceID: retained)
        XCTAssertNil(model.pinRequest)
        XCTAssertNotNil(model.activeCard(kind: "clip", sourceID: retained))
        XCTAssertEqual(model.store.data.clips.count, 2)
        XCTAssertTrue(model.store.data.clips.contains(history))
        let cards = model.store.data.cards
        model.pinOrReveal(kind: "clip", sourceID: "missing")
        model.pinOrReveal(kind: "unknown", sourceID: "tool")
        model.pinOrReveal(kind: "command", sourceID: "")
        XCTAssertEqual(model.store.data.cards, cards)
        XCTAssertTrue(model.store.flush())
    }

    func testQuickPinDoesNotWriteWhenOpeningNewerSchema() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try WorkspaceDatabase(directory: root)
        var newer = WorkspaceData()
        newer.version = 99
        try db.save(newer)
        let model = LauncherModel(directory: root)
        XCTAssertTrue(model.store.isReadOnly)
        let cards = model.store.data.cards
        model.pinOrReveal(kind: "assistant", sourceID: "tool")
        XCTAssertEqual(model.store.data.cards, cards)
        XCTAssertNil(model.pinRequest)
        XCTAssertNil(model.highlightedCard)
        XCTAssertThrowsError(try db.load())
    }
}
