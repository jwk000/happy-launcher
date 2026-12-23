import AppKit
import XCTest
@testable import HappyLauncher

@MainActor
final class ToolIntegrationTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func preferences() throws -> VaultPreferences {
        try XCTUnwrap(VaultPreferences(suiteName: "ToolIntegration-" + UUID().uuidString))
    }

    func testSixFamiliesAndAllDeepLinks() throws {
        let model = LauncherModel(directory: try folder())
        let registry = FeatureRegistry.builtins(defaults: try preferences())
        let layout = registry.sidebar
        let visible = layout.navigation(registry.features).flatMap(\.rows)
        XCTAssertEqual(visible.count, 17)
        XCTAssertEqual(visible.compactMap { $0.id.family }.count, 6)
        let interpreter = LeInterpreter(model: model)
        for family in ToolFamily.allCases {
            let main = try XCTUnwrap(family.pages.first)
            XCTAssertEqual(try interpreter.interpret("打开" + family.title).first?.target, main.rawValue)
            XCTAssertEqual(visible.filter { $0.id.family == family }.count, 1)
            for id in family.pages {
                let row = try XCTUnwrap(registry.features.first { $0.id == id })
                let results = layout.navigation(registry.features, query: row.title).flatMap(\.rows)
                XCTAssertEqual(results.first?.id, id, row.title)
                for alias in id.navigationAliases {
                    XCTAssertEqual(layout.navigation(registry.features, query: alias).first?.rows.first?.id, id, alias)
                    XCTAssertEqual(try interpreter.interpret("打开" + alias).first?.target, id.rawValue, alias)
                }
                XCTAssertEqual(try interpreter.interpret("打开" + row.title).first?.target, id.rawValue, row.title)
                let menuID = layout.representative(id, in: registry.features)
                XCTAssertEqual(layout.destination(for: menuID, searching: false), main)
                XCTAssertEqual(layout.destination(for: id, searching: true), id)
            }
        }
    }

    func testV1SidebarMergesWithoutChangingUserPreferences() throws {
        let root = try folder()
        let defaults = try preferences()
        try defaults.connect(EncryptedVault.open(root))
        let order = ["translation", "desk", "batch", "projects", "imageCompare", "files", "dictation"]
        defaults.set(order, forKey: "managementFeatureOrder")
        defaults.set(["grouped": true, "collapsed": ["daily"], "pinned": ["translation","textTools","batch"],
                      "groups": ["projects":"development"], "hidden": ["desk","dictation","shots"]] as [String:Any],
                     forKey: SidebarLayout.key)
        var registry = FeatureRegistry.builtins(defaults: defaults)
        let layout = registry.sidebar
        let groups = layout.navigation(registry.features)
        XCTAssertEqual(groups.first?.rows.map(\.id), [.translation,.batch])
        XCTAssertTrue(groups.first { $0.id == .development }?.rows.contains { $0.id == .projects } == true)
        XCTAssertFalse(groups.flatMap(\.rows).contains { $0.id.family == .voice })
        XCTAssertEqual(layout.representative(.shots, in: registry.features), .imageCompare)
        XCTAssertEqual(layout.destination(for: .imageCompare, searching: false), .imageCompare)
        XCTAssertEqual(layout.destination(for: .translation, searching: false), .translation)
        XCTAssertNil(defaults.dictionary(forKey: SidebarLayout.key)?["integrated"])
        registry.updateSidebar { $0.integrated = false }
        let reopened = try preferences()
        try reopened.connect(EncryptedVault.open(root))
        let next = FeatureRegistry.builtins(defaults: reopened)
        XCTAssertFalse(next.sidebar.integrated)
        XCTAssertEqual(next.sidebar.navigation(next.features).first?.rows.map(\.id), [.translation,.textTools,.batch])
        XCTAssertEqual(next.sidebar.group(for: .projects), .development)
        XCTAssertEqual(next.sidebar.collapsed, [.daily])
        XCTAssertEqual(reopened.stringArray(forKey: "managementFeatureOrder"), order)
        XCTAssertEqual(next.sidebar.hidden, [.desk,.dictation,.journal,.shots])
    }

    func testDraggingMergedRowsDoesNotResurrectSiblings() throws {
        let defaults = try preferences()
        var registry = FeatureRegistry.builtins(defaults: defaults)
        registry.updateSidebar { $0.grouped = false; $0.hidden = [.journal] }
        let original = registry.sidebar.navigation(registry.features).flatMap(\.rows).map(\.id)
        let i = try XCTUnwrap(original.firstIndex(of: .shots))
        registry.moveRows(in: .all, from: IndexSet(integer:i), to: original.count)
        let next = FeatureRegistry.builtins(defaults: defaults)
        XCTAssertEqual(next.sidebar.navigation(next.features).flatMap(\.rows).map(\.id),
                       original.filter { $0 != .shots } + [.shots])
        XCTAssertEqual(Set(next.features.map(\.id)), Set(ManagementSection.allCases))
        XCTAssertEqual(next.features.count, ManagementSection.allCases.count)
        XCTAssertEqual(next.sidebar.hidden, [.journal])
    }

    func testOriginalCardsAndJournalLinksRetainObjects() throws {
        let root = try folder()
        let model = LauncherModel(directory: root)
        model.planner.voice.importText("保留的转写")
        let voice = try XCTUnwrap(model.planner.book.voices.first)
        let task = PlanItem(title: "关联录音", voice: voice.id.uuidString)
        XCTAssertTrue(model.planner.save(task))
        let routes: [(String,String,ManagementSection)] = [
            ("project","entry-1",.projects), ("favorite","file-1",.files), ("comparison","preset-1",.files),
            ("shots","tool",.shots), ("imageCompare","tool",.imageCompare), ("journal","tool",.journal),
            ("dictation","voice",.dictation), ("textTools","tool",.textTools), ("batch","tool",.batch)]
        for (kind, id, expected) in routes {
            model.manage(CardPlacement(kind: kind, sourceID: id, workspaceID: model.store.activeWorkspace.id,
                                       group: "原布局", size: .large))
            XCTAssertEqual(model.section, expected, kind)
        }
        XCTAssertEqual(model.projects.selection, "entry-1")
        XCTAssertEqual(model.favoriteID, "file-1")
        XCTAssertEqual(model.comparisonID, "preset-1")
        XCTAssertEqual(model.filesPage, .presets)
        model.planner.page = .voice
        model.manage(.planner)
        XCTAssertEqual(model.section, .journal)
        XCTAssertFalse(model.dictation.active)
        XCTAssertFalse(model.planner.voice.recording)
        let next = LauncherModel(directory: root)
        XCTAssertEqual(next.planner.book.voices.first, voice)
        XCTAssertEqual(next.planner.item(task.id)?.voice, voice.id.uuidString)
    }

    func testSearchComparisonPresetDoesNotOpenFavorites() throws {
        let model = LauncherModel(directory: try folder())
        let search = SearchCenter(model: model, defaults: try preferences())
        search.perform(.open, on: SearchHit("comparison:a", "预设", "", "", .tools, .object("comparison", "a")))
        XCTAssertEqual(model.section, .files)
        XCTAssertEqual(model.filesPage, .presets)
        XCTAssertEqual(model.comparisonID, "a")
        XCTAssertNil(model.favoriteID)
    }

    func testTextTransfersAreExplicitAndDoNotStartRequests() throws {
        let model = LauncherModel(directory: try folder())
        model.textTools.input = "原来的草稿"
        model.translation.input = "待翻译"
        model.translation.target = .japanese
        XCTAssertFalse(model.sendText("新内容", toTranslation: true))
        XCTAssertEqual(model.translation.input, "待翻译")
        XCTAssertTrue(model.sendText("新内容", toTranslation: true, replacing: true))
        XCTAssertEqual(model.section, .translation)
        XCTAssertEqual(model.translation.target, .japanese)
        XCTAssertNil(model.translation.request)
        XCTAssertFalse(model.sendText("译文", toTranslation: false))
        XCTAssertTrue(model.sendText("译文", toTranslation: false, replacing: true))
        XCTAssertEqual(model.section, .textTools)
        XCTAssertEqual(model.textTools.previous, "原来的草稿")
        XCTAssertEqual(model.textTools.input, "译文")
        XCTAssertEqual(model.translation.input, "新内容")
        XCTAssertFalse(model.textTools.processing)
    }

    func testAddingFavoritesOnlyStagesLocalFiles() throws {
        let root = try folder()
        let model = LauncherModel(directory: root)
        let file = root.appendingPathComponent("original.txt")
        try Data("untouched".utf8).write(to: file)
        let local = Favorite(title: "文件", location: file.path, isWeb: false)
        let web = Favorite(title: "网页", location: "https://example.com", isWeb: true)
        model.addFavoritesToBatch([local,web])
        XCTAssertTrue(model.batch.files.isEmpty)
        model.comparisonDraft.title = "保留草稿"
        model.addFavoritesToBatch([local,local])
        XCTAssertEqual(model.section, .batch)
        XCTAssertEqual(model.batch.files, [file])
        XCTAssertTrue(model.batch.rows.isEmpty)
        XCTAssertFalse(model.batch.busy)
        XCTAssertEqual(model.comparisonDraft.title, "保留草稿")
        XCTAssertEqual(try Data(contentsOf: file), Data("untouched".utf8))
    }

    func testImageAndComparisonStateSurvivesTabChanges() throws {
        let model = LauncherModel(directory: try folder())
        let image = try ToolImage.finish(ToolImage.bitmap(64,32), name: "fixture")
        let studio = model.studio
        studio.select(image)
        studio.transcript = "保留 OCR 编辑"
        studio.assign(image, leftSide: true)
        model.manage(.imageCompare)
        studio.comparisonMode = .blend
        studio.ratio = 0.6
        studio.zoom = 2
        model.manage(.shots)
        XCTAssertEqual(studio.current?.id, image.id)
        XCTAssertEqual(studio.left?.id, image.id)
        XCTAssertEqual(studio.transcript, "保留 OCR 编辑")
        XCTAssertEqual(studio.comparisonMode, .blend)
        XCTAssertEqual(studio.ratio, 0.6)
        XCTAssertEqual(studio.zoom, 2)
        let result = try ToolImage.load(image.encoded(jpeg: true, longest: 32), name: "smaller.jpg")
        XCTAssertEqual(result.width, 32)
        XCTAssertEqual(result.height, 16)
        XCTAssertEqual(studio.current?.width, 64)
    }
}
