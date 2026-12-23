import AppKit
import Carbon.HIToolbox
import XCTest
@testable import HappyLauncher

final class SearchTests: XCTestCase {
    private func temp() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Search-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testScopePrefixIsExplicitAndPathCaseIsPreserved() {
        XCTAssertEqual(SearchInput("应用： 微信 ", scope: .files).scope, .apps)
        XCTAssertEqual(SearchInput("WiN: Project B", scope: .all).parts, ["project", "b"])
        XCTAssertEqual(SearchInput("file: /Users/Me/Game Title.md", scope: .all).literalPath, "/Users/Me/Game Title.md")
        XCTAssertEqual(SearchInput("https://example.org", scope: .notes).scope, .notes)
        XCTAssertEqual(SearchInput("cmd:Deploy", scope: .all).commandOnly, true)
    }

    func testTitleAliasPinyinFuzzyAndActionRanking() {
        let app = SearchHit("app", "Visual Studio Code", "", "", .apps, .app(URL(fileURLWithPath: "/Code.app"), "code"),
                            aliases: ["VSCode", "Code"])
        let note = SearchHit("note", "资源验收", "", "", .notes, .object("note", "a"),
                             aliases: SearchIndex.spellings("资源验收"), keywords: "气球 速度 VSCode")
        let command = SearchHit("cmd", "测试命令", "", "", .tools, .object("command", "a"), aliases: ["Code"])
        let page = SearchHit("page", "测试命令", "", "", .tools, .page("commands"))
        func ids(_ q: String) -> [String] {
            SearchIndex.rank([[note, command, page, app]], input: SearchInput(q, scope: .all), recent: []).map(\.id)
        }
        XCTAssertEqual(ids("code").first, app.id)
        XCTAssertEqual(ids("vscode").first, app.id)
        XCTAssertEqual(ids("VSCD"), [app.id])
        XCTAssertEqual(ids("zyys"), [note.id])
        XCTAssertEqual(ids("ziyuanyanshou"), [note.id])
        XCTAssertEqual(ids("速度 气球"), [note.id])
        XCTAssertEqual(ids("cmd:测试命令"), [command.id])
        XCTAssertEqual(ids("测试命令").first, page.id)
        XCTAssertEqual(command.primary, "查看命令")
        XCTAssertEqual(ids("file:code"), [])
    }

    func testFileRootsSkipPackagesHiddenLinksDeduplicateAndLimit() throws {
        let root = try temp(), fm = FileManager.default
        let game = root.appendingPathComponent("Game")
        for name in ["Game", ".hidden", "Demo.app/Contents", "node_modules/pkg"] {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("比较 'A'.txt"))
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("Loop"), withDestinationURL: root)
        let index = SearchIndex.files(in: [root, game])
        XCTAssertEqual(Set(index.hits.map(\.title)), ["Game", "比较 'A'.txt"])
        XCTAssertEqual(index.hits.count, 2)
        XCTAssertTrue(SearchIndex.files(in: [root], limit: 1).incomplete)
        XCTAssertTrue(SearchIndex.files(in: [root.appendingPathComponent("missing")]).unavailable)
        let target = try XCTUnwrap(index.hits.first { $0.title.contains("比较") })
        var favorite = SearchHit("favorite", target.title, "", "", .files, .object("favorite", "key"))
        favorite.duplicateKey = target.id
        let hits = SearchIndex.rank([[favorite], index.hits, index.hits], input: SearchInput("比较", scope: .all), recent: [])
        XCTAssertEqual(hits.map(\.id), [favorite.id])
    }

    func testWindowDisambiguationAndRecentOrder() {
        let a = SearchHit("A", "Editor", "App", "", .windows, .window("1"), aliases: ["ProjectApp"], keywords: "/project/a.json")
        let b = SearchHit("B", "Editor", "App", "", .windows, .window("2"), aliases: ["ProjectApp"], keywords: "/project/b.json")
        XCTAssertEqual(SearchIndex.rank([[a,b]], input: SearchInput("win: editor", scope: .all), recent: ["B"]).map(\.id), ["B","A"])
        XCTAssertEqual(SearchIndex.rank([[a,b]], input: SearchInput("win: projectapp a.json", scope: .all), recent: []).map(\.id), ["A"])
    }

    @MainActor func testSearchHotKeyRegistrationAndCrossConflicts() throws {
        let domain = "SearchKeys-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let hotKey = GlobalHotKey(defaults: prefs)
        defer { hotKey.stop() }
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs, search: true), .controlOptionK)
        let key = try XCTUnwrap(DictationShortcut.capture(keyCode: UInt16(kVK_ANSI_K), flags: [.command,.control,.shift,.option]))
        hotKey.registerSearch(key)
        XCTAssertTrue(hotKey.searchError.isEmpty)
        hotKey.registerDictation(key)
        XCTAssertFalse(hotKey.dictationError.isEmpty)
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs, search: true), key)
        hotKey.register(.controlOptionSpace)
        let space = try XCTUnwrap(DictationShortcut.capture(keyCode: UInt16(kVK_Space), flags: [.control,.option]))
        hotKey.registerSearch(space)
        XCTAssertFalse(hotKey.searchError.isEmpty)
        XCTAssertEqual(hotKey.searchChoice, key)
        hotKey.registerSearch(.disabled)
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs, search: true), .disabled)
    }

    @MainActor func testSearchRecentsAliasesAndCommandDoesNotRun() throws {
        _ = NSApplication.shared
        let domain = "SearchObjects-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let model = LauncherModel(directory: try temp())
        let center = SearchCenter(model: model, defaults: prefs)
        center.saveAlias("  vs ", id: "app:fixture")
        XCTAssertEqual(SearchCenter(model: model, defaults: prefs).aliases["app:fixture"], "vs")
        let command = SearchHit("cmd", "Test", "", "", .tools, .object("command", "test"))
        model.section = .settings
        center.perform(.open, on: command)
        XCTAssertEqual(model.section, .commands)
        XCTAssertFalse(model.commands.isRunning)
        center.remember(SearchHit("private", "private", "", "", .windows, .window("win")))
        XCTAssertEqual(center.recents, ["cmd"])
        center.clearRecent()
        XCTAssertTrue(center.recents.isEmpty)
    }

    @MainActor func testSearchSessionDropsOldFilesAndNeverMatchesRawClipboard() async throws {
        _ = NSApplication.shared
        let root = try temp()
        let domain = "SearchSession-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let model = LauncherModel(directory: root)
        let id = model.store.createNote(title: "仅在管理页", text: "UniqueSearchBody")
        model.store.update { $0.clips.append(ClipboardEntry(title: "UniqueSearchBody", text: "UniqueSearchBody")) }
        let center = SearchCenter(model: model, defaults: prefs)
        center.setSpotlight(false)
        center.updateRoots([root.path])
        center.begin()
        defer { center.end() }
        center.text = "file: sqlite"
        center.text = "note: UniqueSearchBody"
        for _ in 0..<100 {
            if !center.hits.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(center.hits.map(\.id), ["note:" + id])
        center.showActions()
        XCTAssertTrue(center.actionsVisible)
        center.perform(.pin, on: try XCTUnwrap(center.current))
        XCTAssertEqual(model.store.activeCards.last?.sourceID, id)
        center.end()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(center.hits.isEmpty)
    }
}
