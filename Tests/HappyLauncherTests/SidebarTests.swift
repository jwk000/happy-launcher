import AppKit
import XCTest
@testable import HappyLauncher

@MainActor
final class SidebarTests: XCTestCase {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func preferences() throws -> VaultPreferences {
        try XCTUnwrap(VaultPreferences(suiteName: "SidebarTests-" + UUID().uuidString))
    }

    func testLegacyOrderAndNewPreferencesSurviveVaultReopen() throws {
        let root = try folder()
        let prefs = try preferences()
        try prefs.connect(EncryptedVault.open(root))
        let oldOrder = ["git", "notes", "unknown", "music", "dictation"]
        prefs.set(oldOrder, forKey: "managementFeatureOrder")
        prefs.set("controlShiftSpace", forKey: "globalHotKey")
        var registry = FeatureRegistry.builtins(defaults: prefs)
        XCTAssertFalse(registry.sidebar.grouped)
        XCTAssertEqual(registry.sidebar.sections(registry.features).first?.rows.prefix(4).map(\.id),
                       [.git, .notes, .music, .dictation])
        registry.updateSidebar {
            $0.grouped = true
            $0.togglePin(.notes)
            $0.togglePin(.git)
            $0.hidden.insert(.music)
            $0.assign(.dictation, to: .daily)
            $0.collapsed.insert(.tools)
        }
        registry.moveRows(in: .pinned, from: IndexSet(integer: 0), to: 2)
        let next = try preferences()
        try next.connect(EncryptedVault.open(root))
        let restored = FeatureRegistry.builtins(defaults: next)
        XCTAssertEqual(restored.sidebar.pinned, [.git, .notes])
        XCTAssertEqual(restored.sidebar.hidden, [.music])
        XCTAssertEqual(restored.sidebar.collapsed, [.tools])
        XCTAssertEqual(restored.sidebar.group(for: .dictation), .daily)
        XCTAssertTrue(restored.sidebar.grouped)
        XCTAssertEqual(next.stringArray(forKey: "managementFeatureOrder"), oldOrder)
        XCTAssertEqual(next.string(forKey: "globalHotKey"), "controlShiftSpace")
        XCTAssertEqual(restored.features.map(\.id), registry.features.map(\.id))
        XCTAssertEqual(restored.cards["music"]?.section, .music)
    }

    func testGroupingDoesNotDuplicateOrDropPagesAndReordersOnlyVisibleSlots() throws {
        let prefs = try preferences()
        var registry = FeatureRegistry.builtins(defaults: prefs)
        let original = registry.features.map(\.id)
        XCTAssertEqual(Set(original), Set(ManagementSection.allCases))
        XCTAssertEqual(registry.cards.count, 27)
        let groups = registry.sidebar.sections(registry.features)
        XCTAssertEqual(groups.map(\.id), SidebarGroup.categories)
        XCTAssertEqual(groups.flatMap(\.rows).count, original.count)
        registry.updateSidebar { $0.togglePin(.notes); $0.hidden.insert(.desk) }
        let rows = registry.sidebar.sections(registry.features).flatMap(\.rows).map(\.id)
        XCTAssertEqual(rows.first, .notes)
        XCTAssertEqual(rows.count, original.count - 1)
        XCTAssertFalse(rows.contains(.desk))
        let daily = try XCTUnwrap(registry.sidebar.sections(registry.features).first { $0.id == .daily })
        registry.moveRows(in: .daily, from: IndexSet(integer: 0), to: daily.rows.count)
        let restored = FeatureRegistry.builtins(defaults: prefs)
        XCTAssertTrue(restored.sidebar.grouped)
        let reordered = restored.features.map(\.id)
        let visible = daily.rows.map(\.id)
        XCTAssertEqual(reordered.filter(visible.contains), Array(visible.dropFirst()) + [visible[0]])
        for i in original.indices where !visible.contains(original[i]) {
            XCTAssertEqual(reordered[i], original[i])
        }
    }

    func testOldTitlesStillFindHiddenPagesAndRouteThroughXiaoLe() throws {
        let model = LauncherModel(directory: try folder())
        var layout = model.registry.sidebar
        layout.hidden = Set(ManagementSection.allCases)
        layout.collapsed = Set(SidebarGroup.categories)
        XCTAssertTrue(layout.sections(model.registry.features).isEmpty)
        let interpreter = LeInterpreter(model: model)
        for feature in model.registry.features where !feature.id.formerTitles.isEmpty {
            for name in feature.id.formerTitles + [feature.title] {
                let results = layout.sections(model.registry.features, query: name).flatMap(\.rows)
                XCTAssertTrue(results.contains { $0.id == feature.id }, name)
                let steps = try interpreter.interpret("打开" + name)
                XCTAssertEqual(steps.first?.verb, .open, name)
                XCTAssertEqual(steps.first?.target, feature.id.rawValue, name)
            }
        }
    }

    func testCardCatalogUsesCurrentWorkspaceAndKeepsOldPlacements() throws {
        let model = LauncherModel(directory: try folder())
        let note = model.store.createNote(title: "同名")
        let other = model.store.createNote(title: "同名")
        let first = model.store.activeWorkspace.id
        let second = Workspace(name: "另一个空间")
        model.store.update { $0.workspaces.append(second) }
        model.store.pin(kind: "note", sourceID: note, workspaceID: first, size: .extraLarge)
        let original = model.store.activeCards
        let options = StartCardGroup.catalog(model).flatMap(\.options)
        XCTAssertEqual(Set(options.map(\.id)).count, options.count)
        XCTAssertTrue(options.allSatisfy { model.registry.cards[$0.id.kind] != nil })
        XCTAssertTrue(options.contains { $0.id.sourceID == note && $0.pinned })
        XCTAssertTrue(options.contains { $0.id.sourceID == other && !$0.pinned })
        model.store.update { $0.activeWorkspaceID = second.id }
        XCTAssertFalse(StartCardGroup.catalog(model).flatMap(\.options).contains { $0.id.sourceID == note && $0.pinned })
        model.store.update { $0.activeWorkspaceID = first }
        XCTAssertEqual(model.store.activeCards, original)
    }

    func testStatusMenuRetainsEveryAction() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        let model = LauncherModel(directory: try folder())
        let menu = delegate.makeStatusMenu(desktop: model.desktop, music: model.music)
        let items = menu.items.flatMap { $0.submenu?.items ?? [$0] }.filter { $0.action != nil }
        let actions = items.compactMap { $0.action.map(NSStringFromSelector) }
        XCTAssertEqual(actions.count, 27)
        XCTAssertTrue(items.allSatisfy { $0.target === delegate })
        XCTAssertEqual(Set(actions), ["showStart","toggleSearch","showGoals","askLe","showToday","addPlan",
            "showDesk","showJournal","showHandoff","collectClipboard","collectCapture","captureRegion",
            "captureScroll","captureOCR","pastePicture","showCompanion","toggleCompanion","newFloatingNote",
            "showActivities","toggleHidden","unlockWindows","showMusic","toggleFloatingMusic","showDictation",
            "showPrivacy","showManagement","quitApp"])
    }

    func testPrivacyPauseNeverErasesRecordingPreference() {
        var settings = ClipboardSettings()
        settings.enabled = true
        settings.collectImages = true
        XCTAssertTrue(settings.recording(privateMode: false))
        XCTAssertFalse(settings.recording(privateMode: true))
        XCTAssertTrue(settings.recording(privateMode: false))
        XCTAssertTrue(settings.collectImages == true)
        settings.enabled = false
        XCTAssertFalse(settings.recording(privateMode: false))
    }
}
