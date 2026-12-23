import AppKit
import SwiftUI
import XCTest
@testable import HappyLauncher

final class DesktopTests: XCTestCase {
    @MainActor func testCompanionConfirmationUsesDisplayedNoteAndDoesNotStartRecording() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LauncherModel(directory: root)
        let suite = "CompanionConfirmation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desktop = FloatingWindows(model: model, defaults: defaults)
        defer { for id in Array(desktop.panels.keys) { desktop.close(id) } }

        XCTAssertNil(desktop.companionNote)
        desktop.openCompanionTool(.notes)
        let note = try XCTUnwrap(desktop.companionNote)
        let panel = try XCTUnwrap(desktop.panels[.note(note.id)])
        model.store.createNote(title: "另一条便签")
        XCTAssertEqual(desktop.companionNote?.id, note.id)
        desktop.openCompanionTool(.notes)
        XCTAssertTrue(desktop.panels[.note(note.id)] === panel)
        XCTAssertEqual(model.store.data.notes.count, 2)

        var requests = 0
        model.presentDictation = { requests += 1 }
        desktop.openCompanionTool(.voice)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(model.dictation.phase, .ready)
    }

    @MainActor func testCompanionWheelWrapsBothWaysAndFollowsClicks() {
        let navigation = CompanionNavigation(.music)
        for expected in [CompanionTool.notes, .voice, .translation, .transfer, .tasks, .planner, .music] {
            navigation.scroll(deltaY: -1, precise: false, timestamp: 1)
            XCTAssertEqual(navigation.selected, expected)
        }
        for expected in [CompanionTool.planner, .tasks, .transfer, .translation, .voice, .notes, .music] {
            navigation.scroll(deltaY: 3, precise: false, timestamp: 2)
            XCTAssertEqual(navigation.selected, expected)
        }
        navigation.select(.transfer)
        navigation.scroll(deltaY: -1, precise: false, timestamp: 3)
        XCTAssertEqual(navigation.selected, .tasks)
    }

    @MainActor func testCompanionPreciseScrollingIgnoresJitterAndResets() {
        let navigation = CompanionNavigation(.notes)
        func move(_ delta: CGFloat, _ time: TimeInterval, began: Bool = false) {
            navigation.scroll(deltaY: delta, precise: true, timestamp: time, began: began)
        }
        move(-20, 1)
        move(-20, 1.5)
        move(20, 1.51)
        move(20, 1.52, began: true)
        XCTAssertEqual(navigation.selected, .notes)
        move(20, 1.53)
        XCTAssertEqual(navigation.selected, .music)
        move(60, 1.55)
        XCTAssertEqual(navigation.selected, .music)
        move(60, 1.7)
        XCTAssertEqual(navigation.selected, .planner)
        move(25, 2)
        navigation.select(.voice)
        move(15, 2.01)
        XCTAssertEqual(navigation.selected, .voice)
    }

    func testDockPaletteAndRecoveryWithOffsetDisplays() {
        let screen = NSRect(x: -1710, y: 70, width: 1600, height: 900)
        let size = NSSize(width: 370, height: 280)
        for x in [-3000.0, -1300, -111, 1900] {
            for y in [-900.0, 70, 350, 2500] {
                let ball = DesktopGeometry.dock(NSRect(x: x, y: y, width: 76, height: 76), in: screen)
                let menu = DesktopGeometry.palette(beside: ball, size: size, in: screen)
                XCTAssertTrue(screen.contains(ball))
                XCTAssertTrue(screen.contains(menu))
                XCTAssertFalse(menu.intersects(ball))
                XCTAssertEqual(ball.midX < screen.midX, menu.midX > ball.midX)
            }
        }
        XCTAssertEqual(DesktopGeometry.fit(NSRect(x: 300, y: -60, width: 3000, height: 2000), to: screen), screen)
    }

    @MainActor func testAllDesktopCardsReferenceOriginalObject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let note = store.createNote(title: "检查", text: "未完成")
        let registry = FeatureRegistry.builtins()
        let mappings: [(String, String, FloatingID, ManagementSection)] = [
            ("music", "player", .music, .music), ("dictation", "voice", .dictation, .dictation),
            ("activities", "active", .tasks, .activities), ("transfers", "active", .transfers, .devices),
            ("note", note, .note(note), .notes)
        ]
        for (kind, key, floating, section) in mappings {
            XCTAssertEqual(registry.cards[kind]?.section, section)
            let first = store.pinToActiveWorkspace(kind: kind, sourceID: key, size: .medium)
            XCTAssertEqual(first, store.pinToActiveWorkspace(kind: kind, sourceID: key, size: .large))
            XCTAssertEqual(store.activeCards.last?.floatingID, floating)
        }
        XCTAssertEqual(store.activeCards.count, 5)
        XCTAssertTrue(store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root).activeCards.map(\.floatingID), mappings.map { $0.2 })
        for card in store.activeCards { store.unpin(card.id) }
        XCTAssertEqual(store.data.notes.first?.text, "未完成")
    }

    @MainActor func testWindowReuseAndActivityUpdates() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = LauncherModel(directory: root)
        let desktop = model.desktop
        let note = model.store.createNote()
        let first = desktop.panel(.note(note)) { Text("记录") }
        let second = desktop.panel(.note(note)) { Text("另一张") }
        XCTAssertTrue(first === second)
        XCTAssertTrue(first.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(first.canBecomeKey)
        let orb = desktop.panel(.companion) { Text("小乐") }
        XCTAssertFalse(orb.canBecomeKey)
        XCTAssertFalse(FloatingID.dictation.canHide)
        first.ignoresMouseEvents = true
        desktop.unlock()
        XCTAssertFalse(first.ignoresMouseEvents)
        model.store.update { $0.notes.removeAll() }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(desktop.panels[.note(note)])
        desktop.close(.companion)
        XCTAssertTrue(model.activities.items.isEmpty)
        model.git.busy = true
        model.devices.jobs["job"] = LANTransferRecord(id: "job", deviceID: "mac", deviceName: "测试机",
                                                      outgoing: true, state: .transferring, completedBytes: 4, totalBytes: 8)
        XCTAssertEqual(model.activities.items.map(\.id), [.transfer("job"), .git])
        XCTAssertEqual(model.activities.items.first?.progress, 0.5)
        model.devices.jobs["job"]?.state = .completed
        XCTAssertEqual(model.activities.items.map(\.id), [.git])
        model.git.busy = false
        XCTAssertTrue(model.activities.items.isEmpty)
    }

    func testCompanionFollowsLeadingActivity() {
        XCTAssertEqual(CompanionTool.tool(for: nil), .notes)
        XCTAssertEqual(CompanionTool.tool(for: .voice), .voice)
        XCTAssertEqual(CompanionTool.tool(for: .music), .music)
        XCTAssertEqual(CompanionTool.tool(for: .transfer("job")), .transfer)
        XCTAssertEqual(CompanionTool.tool(for: .command), .tasks)
        XCTAssertEqual(CompanionTool.tool(for: .sync("mac")), .tasks)
    }
}
