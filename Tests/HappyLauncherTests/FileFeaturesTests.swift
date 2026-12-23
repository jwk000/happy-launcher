import AppKit
import XCTest
@testable import HappyLauncher

final class FileFeaturesTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncherFiles-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.resolvingSymlinksInPath()
    }
    private func file(_ name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }
    private func app(in directory: URL, identifier: String = BeyondCompare.bundleID) throws -> URL {
        let app = directory.appendingPathComponent(UUID().uuidString + ".app")
        let executable = app.appendingPathComponent("Contents/MacOS/bcomp")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist: [String: String] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "bcomp", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return app
    }
    @MainActor func testFavoritesClassifyDeduplicateFollowRenameAndPreserveFiles() throws {
        let root = try directory(), store = WorkspaceStore(directory: root.appendingPathComponent("data"))
        let original = try file("中文 file.txt", in: root)
        let id = try store.addFavorite(url: original)
        let alias = root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        XCTAssertEqual(try store.addFavorite(url: alias), id)
        XCTAssertEqual(store.data.favorites[0].kind, .file)
        let folderID = try store.addFavorite(url: root)
        XCTAssertEqual(store.data.favorites.first { $0.id == folderID }?.kind, .folder)
        let renamed = root.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: original, to: renamed)
        store.refreshFavorites()
        XCTAssertEqual(try store.data.favorites.first { $0.id == id }?.resolvedURL().resolvingSymlinksInPath(), renamed.resolvingSymlinksInPath())
        store.removeFavorites([id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertTrue(store.flush())
    }
    func testCompareArgumentsPreserveSpecialPathsAndUseCorrectMode() throws {
        let root = try directory()
        let left = try file("左 ' $(whoami); file.txt", in: root), right = try file("-right @name.txt", in: root)
        let bundle = try app(in: root)
        let preset = ComparisonPreset(title: "文件", mode: .files, left: try FileReference(url: left), right: try FileReference(url: right))
        let invocation = try BeyondCompare.invocation(preset, favorites: [], app: bundle)
        XCTAssertEqual(invocation.arguments.prefix(1), ["-ro"])
        XCTAssertEqual(invocation.arguments.dropFirst().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, [left.resolvingSymlinksInPath().path, right.resolvingSymlinksInPath().path])
        XCTAssertEqual(invocation.executable.lastPathComponent, "bcomp")
        var duplicate = preset; duplicate.right = duplicate.left; duplicate.left.favoriteID = "linked"
        let pathOnly = Favorite(id: "linked", title: "same", location: left.path, isWeb: false)
        XCTAssertThrowsError(try BeyondCompare.validate(duplicate, favorites: [pathOnly]))
        let directory2 = root.appendingPathComponent("right folder")
        try FileManager.default.createDirectory(at: directory2, withIntermediateDirectories: true)
        let folders = ComparisonPreset(title: "目录", mode: .folders, left: try FileReference(url: root), right: try FileReference(url: directory2))
        let folderInvocation = try BeyondCompare.invocation(folders, favorites: [], app: bundle)
        XCTAssertEqual(Array(folderInvocation.arguments.prefix(2)), ["-ro", "-fv=Folder Compare"])
        XCTAssertEqual(folderInvocation.arguments.dropFirst(2).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, [root.resolvingSymlinksInPath().path, directory2.resolvingSymlinksInPath().path])
    }
    func testCompareRejectsMissingMixedSameAndWebObjects() throws {
        let root = try directory(), left = try file("left.txt", in: root), right = try file("right.txt", in: root)
        var preset = ComparisonPreset(title: "test", mode: .files, left: try FileReference(url: left), right: try FileReference(url: right))
        preset.right = try FileReference(url: root)
        XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []))
        preset.right = preset.left
        XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []))
        preset.right = try FileReference(url: right)
        try FileManager.default.removeItem(at: right)
        XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []))
        XCTAssertThrowsError(try FileReference(url: XCTUnwrap(URL(string: "https://example.com"))))
        XCTAssertThrowsError(try BeyondCompare.executable(in: app(in: root, identifier: "example.unrelated")))
        XCTAssertThrowsError(try BeyondCompare.executable(in: root.appendingPathComponent("missing.app")))
    }
    func testShellPathRoundTripDoesNotExpandMetacharacters() throws {
        let path = "/tmp/中文 ' $(whoami); `uname`\nfilename"
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", "printf '%s' " + BeyondCompare.shellQuoted(path)]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), path)
    }
    @MainActor func testRelocationAndRemovingFavoriteKeepPresetAndCardUsable() throws {
        let root = try directory(), store = WorkspaceStore(directory: root.appendingPathComponent("data"))
        let a = try file("a.txt", in: root), b = try file("b.txt", in: root), c = try file("c.txt", in: root)
        let id = try store.addFavorite(url: a)
        let favorite = try XCTUnwrap(store.data.favorites.first)
        let preset = ComparisonPreset(title: "固定比较", mode: .files, left: try FileReference(favorite: favorite), right: try FileReference(url: b))
        _ = try store.saveComparison(preset)
        let space = store.activeWorkspace
        store.pin(kind: "comparison", sourceID: preset.id, workspaceID: space.id, group: space.groups[0], size: .medium)
        XCTAssertThrowsError(try store.relocateFavorite(id, to: root))
        try store.relocateFavorite(id, to: c)
        XCTAssertEqual(try BeyondCompare.validate(preset, favorites: store.data.favorites).0.resolvingSymlinksInPath(), c.resolvingSymlinksInPath())
        store.removeFavorites([id])
        let retained = try XCTUnwrap(store.comparisonPresets.first)
        XCTAssertEqual(try BeyondCompare.validate(retained, favorites: []).0.resolvingSymlinksInPath(), c.resolvingSymlinksInPath())
        XCTAssertEqual(store.data.cards.first?.sourceID, preset.id)
        XCTAssertTrue(store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root.appendingPathComponent("data")).comparisonPresets.first, retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path))
    }
    @MainActor func testHistoryCleanupDoesNotRemovePresetsOrCardsAndIsBounded() throws {
        let root = try directory(), store = WorkspaceStore(directory: root.appendingPathComponent("data"))
        let preset = ComparisonPreset(title: "compare", mode: .files, left: try FileReference(url: file("a.txt", in: root)), right: try FileReference(url: file("b.txt", in: root)))
        _ = try store.saveComparison(preset)
        let space = store.activeWorkspace
        store.pin(kind: "comparison", sourceID: preset.id, workspaceID: space.id, group: space.groups[0], size: .medium)
        for _ in 0..<205 { store.recordComparison(ComparisonHistory(comparison: preset, status: "已启动", message: "test")) }
        XCTAssertEqual(store.comparisonHistory.count, 200)
        store.clearComparisonHistory()
        XCTAssertTrue(store.comparisonHistory.isEmpty)
        XCTAssertEqual(store.comparisonPresets, [preset])
        XCTAssertEqual(store.data.cards.count, 1)
        XCTAssertTrue(store.flush())
    }
    @MainActor func testVersionTwoMigrationPreservesTextAndFavorites() throws {
        let root = try directory(), db = try WorkspaceDatabase(directory: root)
        var data = WorkspaceData(); data.version = 2
        data.notes = [NoteDocument(title: "JSON", text: "{draft", jsonMode: true)]
        data.clips = [ClipboardEntry(title: "snippet", text: "keep", retained: true)]
        data.favorites = [Favorite(title: "link", location: "https://example.com", isWeb: true)]
        try db.save(data)
        let store = WorkspaceStore(directory: root)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion)
        XCTAssertEqual(store.data.notes, data.notes)
        XCTAssertEqual(store.data.clips, data.clips)
        XCTAssertEqual(store.data.favorites, data.favorites)
        XCTAssertTrue(store.comparisonPresets.isEmpty)
        let backup = root.appendingPathComponent("workspace-v2-backup.json")
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceData.self, from: VaultRecord(backup).read()).version, 2)
        XCTAssertTrue(store.flush())
    }

    func testTwoAndThreeWayMergeArgumentsAndOutputRemainSeparate() throws {
        let root = try directory(), left = try file("left ' $(literal).txt", in: root), right = try file("right.txt", in: root)
        let output = root.appendingPathComponent("合并 result.txt"), bundle = try app(in: root)
        var preset = ComparisonPreset(title: "merge", mode: .merge, left: try FileReference(url: left), right: try FileReference(url: right), outputPath: output.path)
        let two = try BeyondCompare.invocation(preset, favorites: [], app: bundle)
        XCTAssertEqual(Array(two.arguments.prefix(5)), ["-fv=Text Merge", "-ro1", "-ro2", "-ro3", "-mergeoutput=" + output.path])
        XCTAssertEqual(two.arguments.suffix(2).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, [left.resolvingSymlinksInPath().path, right.resolvingSymlinksInPath().path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        let ancestor = try file("ancestor.txt", in: root)
        preset.ancestor = try FileReference(url: ancestor)
        let three = try BeyondCompare.invocation(preset, favorites: [], app: bundle)
        let centerArgument = try XCTUnwrap(three.arguments.first { $0.hasPrefix("-center=") })
        XCTAssertEqual(URL(fileURLWithPath: String(centerArgument.dropFirst(8))).resolvingSymlinksInPath().path, ancestor.resolvingSymlinksInPath().path)
        XCTAssertFalse(three.arguments.contains("-ro"))
        XCTAssertFalse(three.arguments.contains("-automerge"))
        try Data("existing output".utf8).write(to: output)
        _ = try BeyondCompare.validate(preset, favorites: [])
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "existing output")
    }

    func testMergeRejectsInputAliasesAndInvalidDestinations() throws {
        let root = try directory(), left = try file("left.txt", in: root), right = try file("right.txt", in: root)
        let ancestor = try file("ancestor.txt", in: root)
        var preset = ComparisonPreset(title: "merge", mode: .merge, left: try FileReference(url: left), right: try FileReference(url: right), ancestor: try FileReference(url: ancestor))
        let hard = root.appendingPathComponent("hard.txt"), symbolic = root.appendingPathComponent("symbolic.txt")
        try FileManager.default.linkItem(at: left, to: hard)
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: right)
        for path in [left.path, right.path, ancestor.path, hard.path, symbolic.path, root.path, "relative.txt", root.appendingPathComponent("missing/out.txt").path] {
            preset.outputPath = path
            XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []), path)
        }
        preset.outputPath = root.appendingPathComponent("good.txt").path
        preset.ancestor = try FileReference(url: root)
        XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []))
        preset.ancestor = try FileReference(url: ancestor)
        try FileManager.default.removeItem(at: ancestor)
        XCTAssertThrowsError(try BeyondCompare.validate(preset, favorites: []))
    }

    @MainActor func testFinderServiceCopiesMultipleURLsAndLegacyPathsWithoutExecuting() throws {
        let source = NSPasteboard.withUniqueName(), destination = NSPasteboard.withUniqueName()
        defer { source.releaseGlobally(); destination.releaseGlobally() }
        let urls = [URL(fileURLWithPath: "/tmp/中文 ' $(literal).txt"), URL(fileURLWithPath: "/tmp/folder name")]
        source.writeObjects(urls as [NSURL])
        try FinderPathService.copy(from: source, to: destination, shell: false)
        XCTAssertEqual(destination.string(forType: .string), urls.map(\.path).joined(separator: "\n"))
        try FinderPathService.copy(from: source, to: destination, shell: true)
        XCTAssertEqual(destination.string(forType: .string), urls.map { BeyondCompare.shellQuoted($0.path) }.joined(separator: " "))
        source.clearContents()
        source.setPropertyList(["/tmp/legacy file"], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        try FinderPathService.copy(from: source, to: destination, shell: false)
        XCTAssertEqual(destination.string(forType: .string), "/tmp/legacy file")
        source.clearContents(); source.setString("ordinary text", forType: .string)
        XCTAssertThrowsError(try FinderPathService.copy(from: source, to: destination, shell: false))
        XCTAssertEqual(destination.string(forType: .string), "/tmp/legacy file")
    }

    @MainActor func testVersionThreePresetsMigrateAndMergeRoundTripsWithCards() throws {
        let root = try directory(), dataDirectory = root.appendingPathComponent("data")
        let db = try WorkspaceDatabase(directory: dataDirectory)
        var data = WorkspaceData(); data.version = 3
        let left = try FileReference(url: file("left.txt", in: root)), right = try FileReference(url: file("right.txt", in: root))
        data.comparisonPresets = [ComparisonPreset(title: "old", mode: .files, left: left, right: right)]
        try db.save(data)
        let store = WorkspaceStore(directory: dataDirectory)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion)
        XCTAssertEqual(store.comparisonPresets, data.comparisonPresets)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceData.self, from: VaultRecord(dataDirectory.appendingPathComponent("workspace-v3-backup.json")).read()).version, 3)
        let merge = ComparisonPreset(title: "merge", mode: .merge, left: left, right: right, ancestor: left, outputPath: root.appendingPathComponent("output.txt").path)
        _ = try store.saveComparison(merge)
        store.pin(kind: "comparison", sourceID: merge.id, workspaceID: store.activeWorkspace.id, group: store.activeWorkspace.groups[0], size: .large)
        XCTAssertTrue(store.flush())
        let reopened = WorkspaceStore(directory: dataDirectory)
        XCTAssertEqual(reopened.comparisonPresets.first, merge)
        XCTAssertEqual(reopened.data.cards.first?.sourceID, merge.id)
    }
}
