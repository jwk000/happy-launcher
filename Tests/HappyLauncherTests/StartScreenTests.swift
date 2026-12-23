import AppKit
import Carbon.HIToolbox
import XCTest
@testable import HappyLauncher

final class StartScreenTests: XCTestCase {
    @MainActor func testManagementOrderPersistsMovesAndKeepsNewFeatures() throws {
        let domain = "ManagementOrderTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        var registry = FeatureRegistry.builtins(defaults: prefs)
        let original = registry.features.map(\.id)
        let clipboard = try XCTUnwrap(original.firstIndex(of: .clipboard))
        registry.moveFeatures(from: IndexSet(integer: clipboard), to: 0)
        XCTAssertEqual(registry.features.map(\.id), [.clipboard] + original.filter { $0 != .clipboard })
        registry.moveFeatures(from: IndexSet(integer: 0), to: original.count)
        let restored = FeatureRegistry.builtins(defaults: prefs)
        XCTAssertEqual(restored.features.map(\.id), original.filter { $0 != .clipboard } + [.clipboard])
        XCTAssertEqual(restored.cards["clipboard-history"]?.section, .clipboard)

        prefs.set(["notes", "removed", "notes", "git"], forKey: "managementFeatureOrder")
        let upgraded = FeatureRegistry.builtins(defaults: prefs)
        XCTAssertEqual(upgraded.features.map(\.id), [.notes, .git] + original.filter { $0 != .notes && $0 != .git })
    }

    func testShortcutMigrationRespectsCustomChoices() throws {
        let domain = "StartScreenTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        XCTAssertEqual(HotKeyChoice.startupChoice(in: prefs), .controlSpace)
        XCTAssertEqual(HotKeyChoice.controlSpace.modifiers, UInt32(controlKey))
        prefs.set("optionSpace", forKey: "globalHotKey")
        XCTAssertEqual(HotKeyChoice.startupChoice(in: prefs), .controlSpace)
        for choice in [HotKeyChoice.disabled, .controlShiftSpace, .controlOptionSpace, .controlSpace] {
            prefs.set(choice.rawValue, forKey: "globalHotKey")
            XCTAssertEqual(HotKeyChoice.startupChoice(in: prefs), choice)
        }
        prefs.set(true, forKey: "hasChosenStartShortcut")
        prefs.set("optionSpace", forKey: "globalHotKey")
        XCTAssertEqual(HotKeyChoice.startupChoice(in: prefs), .optionSpace)
    }

    @MainActor func testQuickAddUsesCurrentWorkspaceAndPreservesExistingPlacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let id = store.createNote()
        let first = try XCTUnwrap(store.pinToActiveWorkspace(kind: "note", sourceID: id, size: .large))
        XCTAssertEqual(store.data.cards.first?.group, store.activeWorkspace.groups.first)
        store.update {
            $0.workspaces[0].groups.append("旧分组")
            $0.cards[0].group = "旧分组"
        }
        XCTAssertEqual(store.pinToActiveWorkspace(kind: "note", sourceID: id, size: .extraLarge), first)
        XCTAssertEqual(store.data.cards.count, 1)
        XCTAssertEqual(store.data.cards.first?.size, .large)
        let next = Workspace(name: "设计", groups: ["草稿"])
        store.update { $0.workspaces.append(next); $0.activeWorkspaceID = next.id }
        let second = try XCTUnwrap(store.pinToActiveWorkspace(kind: "note", sourceID: id, size: .large))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(store.data.cards.last?.group, "草稿")
        XCTAssertTrue(store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root).data.cards, store.data.cards)
    }

    @MainActor func testFlatOrderAcrossLegacyGroupsAndFilteredMovesPersist() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let other = Workspace(name: "其他")
        store.update {
            $0.workspaces[0].groups = ["旧甲", "旧乙"]
            $0.workspaces.append(other)
        }
        let workspaceID = store.activeWorkspace.id
        let first = store.pin(kind: "command", sourceID: "a", workspaceID: workspaceID, group: "旧乙", size: .medium)
        let hidden = store.pin(kind: "command", sourceID: "b", workspaceID: workspaceID, size: .large)
        let outside = store.pin(kind: "command", sourceID: "a", workspaceID: other.id, size: .large)
        let middle = store.pin(kind: "command", sourceID: "c", workspaceID: workspaceID, size: .medium)
        let last = store.pin(kind: "command", sourceID: "d", workspaceID: workspaceID, size: .medium)
        XCTAssertEqual(store.pin(kind: "command", sourceID: "a", workspaceID: workspaceID, size: .large), first)
        XCTAssertEqual(store.activeCards.map(\.id), [first, hidden, middle, last])
        let visible = store.activeCards.filter { $0.id != hidden }
        store.moveCard(first, to: 2, in: visible)
        XCTAssertEqual(store.data.cards.map(\.id), [middle, hidden, outside, last, first])
        store.moveCard(first, to: 1, in: visible) // stale snapshot
        store.moveCard(first, to: -1, in: store.activeCards)
        store.moveCard(outside, to: 0, in: store.data.cards)
        store.resizeCard(outside, to: .medium)
        XCTAssertEqual(store.data.cards.map(\.id), [middle, hidden, outside, last, first])
        XCTAssertEqual(store.data.cards[2].size, .large)
        store.moveCard(last, to: 0, in: store.activeCards)
        store.resizeCard(first, to: .large)
        XCTAssertEqual(store.activeCards.map(\.id), [last, middle, hidden, first])
        XCTAssertEqual(store.activeCards.last?.size, .large)
        XCTAssertEqual(store.activeCards.last?.group, "旧乙")
        XCTAssertTrue(store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root).data.cards, store.data.cards)
    }

    func testMixedSizeDragTargetsFollowVisualOrder() {
        let grid = CardGridGeometry(width: 784, sizes: [.large, .extraLarge, .medium, .large])
        XCTAssertEqual(grid.frames[0], CGRect(x: 0, y: 0, width: 304, height: 304))
        XCTAssertEqual(grid.frames[1].origin, CGPoint(x: 0, y: 320))
        XCTAssertEqual(grid.frames[2].origin, CGPoint(x: 0, y: 640))
        for (i, frame) in grid.frames.enumerated() {
            XCTAssertEqual(grid.destination(at: CGPoint(x: frame.midX, y: frame.midY)), i)
        }
        XCTAssertEqual(grid.destination(at: CGPoint(x: 600, y: -5)), 0)
        XCTAssertEqual(grid.destination(at: CGPoint(x: 630, y: 400)), 1)
        XCTAssertEqual(grid.destination(at: CGPoint(x: 0, y: grid.size.height + 100)), 3)
        XCTAssertNil(CardGridGeometry(width: 100, sizes: []).destination(at: .zero))
    }

    func testFourCardSizes() {
        let sizes = CardSize.allCases
        XCTAssertEqual(sizes.map(\.rawValue), ["M", "L", "XL", "XXL"])
        let frames = sizes.map { CardGridGeometry(width: 784, sizes: [$0]).frames[0] }
        XCTAssertEqual(frames[0].size, CGSize(width: 304, height: 144))
        XCTAssertEqual(frames[1].size, CGSize(width: 304, height: 304))
        XCTAssertEqual(frames[2].size, CGSize(width: 624, height: 304))
        XCTAssertEqual(frames[3].size, CGSize(width: 624, height: 464))
    }

    func testLegacySmallCardLoadsAsMediumWithoutCreatingSyncConflict() throws {
        let payload = Data(#"{"workspace":{"id":"a","name":"A","groups":["g"]},"cards":[{"id":"c","kind":"favorite","sourceID":"f","workspaceID":"a","group":"g","size":"S"}]}"#.utf8)
        let layout = try JSONDecoder().decode(SyncLayout.self, from: payload)
        XCTAssertEqual(layout.cards.first?.size, .medium)
        XCTAssertEqual(try SyncCodec.encode(layout.cards[0].size), Data(#""M""#.utf8))
        XCTAssertThrowsError(try JSONDecoder().decode(CardSize.self, from: Data(#""unknown""#.utf8)))

        let revision = SyncRevision.make(key: "layout:a", parents: [], author: "peer", payload: payload)
        var data = WorkspaceData(workspaces: [layout.workspace], cards: layout.cards,
                                 syncState: SyncState(revisions: [revision.id: revision], applied: [revision.key: revision.id]))
        SyncCodec.recordLocal(&data)
        XCTAssertEqual(data.syncState?.applied[revision.key], revision.id)
        data.cards[0].size = .large
        SyncCodec.recordLocal(&data)
        XCTAssertNotEqual(data.syncState?.applied[revision.key], revision.id)
    }

    func testDragResizeFollowsEachDimension() {
        let down = CGSize(width: 0, height: 60)
        let up = CGSize(width: 0, height: -60)
        let right = CGSize(width: 60, height: 0)
        let left = CGSize(width: -60, height: 0)
        XCTAssertEqual(CardSize.medium.resized(by: up), .medium)
        XCTAssertEqual(CardSize.medium.resized(by: down), .large)
        XCTAssertEqual(CardSize.large.resized(by: up), .medium)
        XCTAssertEqual(CardSize.large.resized(by: right), .extraLarge)
        XCTAssertEqual(CardSize.extraLarge.resized(by: left), .large)
        XCTAssertEqual(CardSize.extraLarge.resized(by: down), .doubleExtraLarge)
        XCTAssertEqual(CardSize.doubleExtraLarge.resized(by: up), .extraLarge)
        XCTAssertEqual(CardSize.doubleExtraLarge.resized(by: down), .doubleExtraLarge)
        for size in CardSize.allCases {
            XCTAssertEqual(size.resized(by: CGSize(width: 4, height: 4)), size)
        }
    }

    @MainActor func testCardDefaultsAndNewSizesPersist() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        for definition in FeatureRegistry.builtins().cards.values {
            let expected: CardSize = switch definition.kind {
            case "note", "clipboard-history", "transfers": .large
            default: .medium
            }
            XCTAssertEqual(definition.defaultSize, expected, definition.kind)
        }
        let id = try XCTUnwrap(store.pinToActiveWorkspace(kind: "command", sourceID: "a", size: .medium))
        for size in CardSize.allCases {
            store.resizeCard(id, to: size)
            XCTAssertTrue(store.flush())
            XCTAssertEqual(WorkspaceStore(directory: root).activeCards.first?.size, size)
        }
    }

    @MainActor func testEscapeWithEditorFocus() throws {
        _ = NSApplication.shared
        let window = StartWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 100),
                                 styleMask: .borderless, backing: .buffered, defer: false)
        let text = NSTextView(frame: window.contentView!.bounds)
        window.contentView = text
        XCTAssertTrue(window.makeFirstResponder(text))
        var dismissals = 0
        window.onEscape = { dismissals += 1 }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                   isARepeat: false, keyCode: UInt16(kVK_Escape)))
        window.sendEvent(escape)
        XCTAssertEqual(dismissals, 1)
        text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(text.hasMarkedText())
        window.cancelOperation(nil)
        XCTAssertEqual(dismissals, 1)
    }
}
