import AppKit
import XCTest
@testable import HappyLauncher

@MainActor final class SettingsIntegrationTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func preferences() throws -> VaultPreferences {
        try XCTUnwrap(VaultPreferences(suiteName: "Settings-\(UUID().uuidString)"))
    }

    func testDefaultSystemSettingsAnchorAndOriginalSplitPositions() throws {
        let defaults = try preferences()
        var registry = FeatureRegistry.builtins(defaults: defaults)
        let ids = registry.features.map(\.id)
        let groups = registry.sidebar.navigation(registry.features)
        XCTAssertEqual(groups.map(\.id), SidebarGroup.categories)
        XCTAssertEqual(groups.flatMap(\.rows).count, 17)
        XCTAssertEqual(groups.first { $0.id == .system }?.rows.map(\.id), [.devices, .workspace, .settings])
        for page in ToolFamily.settings.pages {
            XCTAssertEqual(registry.sidebar.representative(page, in: registry.features), .settings)
        }
        XCTAssertNil(defaults.dictionary(forKey: SidebarLayout.key))
        XCTAssertNil(defaults.stringArray(forKey: "managementFeatureOrder"))
        registry.moveRows(in: .system, from: [2], to: 0)
        let reordered = registry.sidebar.navigation(registry.features)
        XCTAssertEqual(reordered.first { $0.id == .system }?.rows.map(\.id), [.settings, .devices, .workspace])
        for id in [ManagementSection.search, .privacy] {
            XCTAssertEqual(ids.firstIndex(of: id), registry.features.firstIndex { $0.id == id })
        }
        registry.updateSidebar { $0.integrated = false }
        let reopened = FeatureRegistry.builtins(defaults: defaults)
        let split = reopened.sidebar.navigation(reopened.features)
        XCTAssertEqual(split.flatMap(\.rows).count, 25)
        XCTAssertTrue(split.first { $0.id == .tools }?.rows.contains { $0.id == .search } == true)
        XCTAssertEqual(split.first { $0.id == .system }?.rows.map(\.id), [.settings, .devices, .privacy, .workspace])
    }

    func testMergedPinsAndHiddenPagesDoNotRewriteExistingPreferences() throws {
        let db = try EncryptedVault.open(directory())
        let defaults = try preferences()
        try defaults.connect(db)
        let order = ["workspace", "privacy", "assistant", "settings", "search"]
        defaults.set(order, forKey: "managementFeatureOrder")
        defaults.set(["grouped": false, "integrated": true, "pinned": ["search", "notes", "privacy"],
                      "hidden": ["settings"], "groups": ["privacy": "daily"],
                      "collapsed": ["tools"]] as [String: Any], forKey: SidebarLayout.key)
        let old = try XCTUnwrap(db.get("preferences"))
        var registry = FeatureRegistry.builtins(defaults: defaults)
        let layout = registry.sidebar
        let visible = layout.navigation(registry.features)
        XCTAssertEqual(visible.first?.rows.map(\.id), [.search, .notes])
        XCTAssertEqual(layout.destination(for: .search, searching: false), .search)
        XCTAssertEqual(layout.representative(.privacy, in: registry.features), .search)
        XCTAssertEqual(layout.navigation(registry.features, query: "设置").first?.rows.first?.id, .settings)
        XCTAssertEqual(try db.get("preferences"), old)
        registry.updateSidebar { $0.integrated = false }
        let restored = try preferences()
        try restored.connect(db)
        let next = FeatureRegistry.builtins(defaults: restored)
        XCTAssertEqual(next.sidebar.navigation(next.features).first?.rows.map(\.id), [.search, .notes, .privacy])
        XCTAssertEqual(next.sidebar.hidden, [.settings])
        XCTAssertEqual(next.sidebar.group(for: .privacy), .daily)
        XCTAssertEqual(next.sidebar.collapsed, [.tools])
        XCTAssertFalse(next.sidebar.grouped)
        XCTAssertEqual(restored.stringArray(forKey: "managementFeatureOrder"), order)
    }

    func testCustomGroupAndHiddenSearchLeavesRemainReachable() throws {
        let registry = FeatureRegistry.builtins(defaults: try preferences())
        var layout = registry.sidebar
        layout.assign(.privacy, to: .daily)
        let rows = layout.navigation(registry.features)
        XCTAssertTrue(rows.first { $0.id == .daily }?.rows.contains { $0.id == .privacy } == true)
        XCTAssertEqual(rows.flatMap(\.rows).filter { $0.id.family == .settings }.count, 1)
        layout.hidden.formUnion(ToolFamily.settings.pages)
        XCTAssertFalse(layout.navigation(registry.features).flatMap(\.rows).contains { $0.id.family == .settings })
        for (query, id) in [("搜索设置", ManagementSection.search), ("Spotlight", .search),
                            ("应用别名", .search), ("密码备份", .privacy), ("隐私模式", .privacy), ("通用", .settings)] {
            XCTAssertEqual(layout.navigation(registry.features, query: query).first?.rows.first?.id, id, query)
            XCTAssertEqual(layout.destination(for: id, searching: true), id)
        }
    }

    func testXiaoLeKeepsSearchActionSeparateFromSearchSettings() async throws {
        _ = NSApplication.shared
        let model = LauncherModel(directory: try directory())
        var opened = 0
        model.presentSearch = { opened += 1 }
        model.section = .notes
        let assistant = model.assistant
        assistant.suggest("打开万能搜索")
        await assistant.execute()
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(model.section, .notes)
        for (command, page) in [("打开万能搜索配置", ManagementSection.search), ("打开隐私与安全", .privacy),
                                ("打开设置", .settings), ("打开搜索设置", .search)] {
            assistant.suggest(command)
            XCTAssertTrue(assistant.canRun, command)
            await assistant.execute()
            XCTAssertEqual(model.section, page, command)
            XCTAssertEqual(opened, 1)
        }
    }

    func testSettingsNavigationPreservesSearchAndPrivacyData() throws {
        let prefs = try preferences()
        let root = try directory()
        let model = LauncherModel(directory: root)
        let db = try EncryptedVault.open(root)
        try prefs.connect(db)
        prefs.set("disabled", forKey: "searchShortcut")
        prefs.set(["app:sample": "sample"], forKey: "search.appAliases")
        prefs.set(["/fixture"], forKey: "search.roots")
        prefs.set(false, forKey: "search.spotlight")
        prefs.set(["app:sample"], forKey: "search.recent")
        let keys = [Privacy.mode, Privacy.denyAI, Privacy.denyAudio, Privacy.cloudDictation, Privacy.disableCopy]
        for key in keys { prefs.set(true, forKey: key) }
        let center = SearchCenter(model: model, defaults: prefs)
        for page in ToolFamily.settings.pages {
            center.perform(.open, on: SearchHit("page:" + page.rawValue, "管理", "", "", .tools, .page(page.rawValue)))
            XCTAssertEqual(model.section, page)
        }
        model.openPrivacy(.speech)
        XCTAssertEqual(model.section, .privacy)
        XCTAssertEqual(model.privacyTarget, .speech)
        model.openPrivacy(.storage)
        XCTAssertEqual(model.privacyTarget, .storage)
        model.manage(.search)
        XCTAssertNil(model.privacyTarget)
        model.manage(.privacy)
        XCTAssertNil(model.privacyTarget)
        let reopened = try preferences()
        try reopened.connect(db)
        let next = SearchCenter(model: model, defaults: reopened)
        XCTAssertEqual(next.aliases, ["app:sample": "sample"])
        XCTAssertEqual(next.roots, ["/fixture"])
        XCTAssertFalse(next.spotlightEnabled)
        XCTAssertTrue(next.recents.contains("app:sample"))
        XCTAssertFalse(next.active)
        XCTAssertEqual(DictationShortcut.startupChoice(in: reopened, search: true), .disabled)
        for key in keys { XCTAssertTrue(reopened.bool(forKey: key)) }
    }
}
