import AppKit
import XCTest
@testable import HappyLauncher

final class TextFeaturesTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncherTextTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testJSONFormattingPreservesExactLexemesAndDuplicateKeys() throws {
        let input = #"{ "n":900719925474099312345678901234567890,"n":-0.0E+999,"escaped":"\u4f60\n\"", "array":[true,null,{}] }"#
        let parsed = JSONDocument(input)
        XCTAssertNil(parsed.issue)
        XCTAssertEqual(parsed.duplicateKeys, 1)
        let formatted = try parsed.formatted()
        XCTAssertTrue(formatted.contains("900719925474099312345678901234567890"))
        XCTAssertTrue(formatted.contains("-0.0E+999"))
        XCTAssertTrue(formatted.contains(#""escaped": "\u4f60\n\"""#))
        XCTAssertEqual(try JSONDocument(formatted).formatted(compact: true), try parsed.formatted(compact: true))
        XCTAssertEqual(try JSONDocument(formatted).formatted(), formatted)
        XCTAssertEqual(JSONDocument(#"{"a":1,"\u0061":2}"#).duplicateKeys, 1)
    }
    func testJSONRejectsInvalidSyntaxWithoutProducingReplacement() {
        for text in ["", "{", "[1,]", "{\"a\":}", "{a:1}", "01", "1.", "+1", "NaN", "true false", "// comment\n{}", #""\q""#, "\"bad\nstring\"", "[}"] {
            let parsed = JSONDocument(text)
            XCTAssertNotNil(parsed.issue, text)
            XCTAssertThrowsError(try parsed.formatted(), text)
        }
        let invalid = "{\n  \"你\": 1,\n}"
        XCTAssertTrue(JSONDocument(invalid).status(in: invalid).contains("第 3 行，第 1 列"))
        XCTAssertNotNil(JSONDocument(String(repeating: "[", count: 257) + "0" + String(repeating: "]", count: 257)).issue)
        XCTAssertNotNil(JSONDocument(String(repeating: " ", count: JSONDocument.maximumLength + 1)).issue)
        for text in ["null", "42", #""你好😀""#, "[]", "{}", "[1e-999, -0, true, false]"] {
            XCTAssertNil(JSONDocument(text).issue, text)
        }
    }
    @MainActor func testFormatIsUndoableAndInvalidDraftIsUnchanged() {
        let view = NoteTextView()
        view.isRichText = false; view.allowsUndo = true
        view.string = "{\"number\":123,\"text\":\"你好\"}"
        let original = view.string
        let actions = NoteEditorActions(); actions.textView = view
        actions.format(compact: false)
        XCTAssertNotEqual(view.string, original)
        XCTAssertTrue(view.undoManager?.canUndo == true)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, original)
        view.string = "{ unfinished"
        actions.format(compact: false)
        XCTAssertEqual(view.string, "{ unfinished")
    }
    @MainActor func testMonitorDefaultOffPauseResumeExclusionsAndSelfCopy() throws {
        let store = WorkspaceStore(directory: try directory())
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        func copy(_ text: String) { board.clearContents(); board.setString(text, forType: .string) }
        copy("before enable")
        let monitor = ClipboardHistoryMonitor(store: store, pasteboard: board)
        monitor.poll(); XCTAssertTrue(store.data.clips.isEmpty)
        XCTAssertFalse(store.clipboardSettings.enabled)
        copy("still disabled"); monitor.poll(); XCTAssertTrue(store.data.clips.isEmpty)
        store.setClipboardEnabled(true)
        copy("new text"); monitor.poll(sourceApp: "Editor", sourceBundleID: "example.editor")
        XCTAssertEqual(store.data.clips.first?.text, "new text")
        XCTAssertEqual(store.data.clips.first?.sourceApp, "Editor")
        store.setClipboardEnabled(false); copy("while paused"); store.setClipboardEnabled(true)
        monitor.poll(); XCTAssertEqual(store.data.clips.count, 1)
        copy("password"); monitor.poll(sourceBundleID: "com.apple.Passwords")
        copy("secret marked"); board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")); monitor.poll()
        copy("own copy"); board.setString("1", forType: WorkspaceStore.ownCopyType); monitor.poll()
        copy(String(repeating: "x", count: WorkspaceStore.clipboardTextLimit + 1)); monitor.poll()
        XCTAssertEqual(store.data.clips.count, 1)
        XCTAssertTrue(store.flush())
    }
    @MainActor func testExplicitPauseSurvivesRestart() throws {
        let root = try directory(), store = WorkspaceStore(directory: root)
        store.setClipboardEnabled(false)
        XCTAssertTrue(store.flush())
        let restored = WorkspaceStore(directory: root)
        XCTAssertFalse(restored.clipboardSettings.enabled)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardHistoryMonitor(store: restored, pasteboard: board)
        board.clearContents()
        board.setString("paused", forType: .string)
        monitor.poll()
        XCTAssertTrue(restored.data.clips.isEmpty)
        XCTAssertNotNil(restored.captureClipboard(board))
    }

    @MainActor private func bitmap(_ format: NSBitmapImageRep.FileType = .png) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        memset(try XCTUnwrap(rep.bitmapData), 0xff, rep.bytesPerRow * rep.pixelsHigh)
        return try XCTUnwrap(rep.representation(using: format, properties: [:]))
    }

    @MainActor func testFilesOverrideTextAndPreviewAcrossItems() throws {
        let store = WorkspaceStore(directory: try directory())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        store.setClipboardEnabled(true)
        let monitor = ClipboardHistoryMonitor(store: store, pasteboard: board)
        let png = try bitmap()
        for type: NSPasteboard.PasteboardType in [.fileURL, .URL, .init("NSFilenamesPboardType"),
                .init("com.apple.pasteboard.promised-file-url"), .init("NSFilesPromisePboardType")] {
            board.clearContents()
            board.setString("picture.png", forType: .string)
            board.setData(png, forType: .png)
            if type.rawValue == "NSFilenamesPboardType" {
                board.setPropertyList(["/tmp/picture.png"], forType: type)
            } else {
                board.setString("file:///tmp/picture.png", forType: type)
            }
            monitor.poll()
            XCTAssertNil(store.captureClipboard(board), type.rawValue)
            XCTAssertTrue(store.data.clips.isEmpty, type.rawValue)
        }
        let first = NSPasteboardItem(), second = NSPasteboardItem()
        first.setString("dummy", forType: .string)
        second.setString("file:///tmp/folder/", forType: .fileURL)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([first, second]))
        monitor.poll()
        XCTAssertTrue(store.data.clips.isEmpty)
        board.clearContents()
        board.setString("/tmp/picture.png", forType: .string)
        monitor.poll()
        XCTAssertEqual(store.data.clips.first?.text, "/tmp/picture.png")
    }

    @MainActor func testImageHistoryRoundTripPinCleanupAndLocalOnlySync() throws {
        let root = try directory(), store = WorkspaceStore(directory: root)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        store.setClipboardEnabled(true)
        let monitor = ClipboardHistoryMonitor(store: store, pasteboard: board)
        let png = try bitmap()
        func writeImage() {
            board.clearContents()
            board.setString("fallback", forType: .string)
            board.setData(png, forType: .png)
        }
        writeImage()
        monitor.poll(sourceBundleID: "com.apple.Passwords")
        writeImage()
        board.setString("1", forType: .init("org.nspasteboard.TransientType"))
        monitor.poll()
        XCTAssertTrue(store.data.clips.isEmpty)
        writeImage()
        monitor.poll(); XCTAssertTrue(store.data.clips.isEmpty)
        store.update { $0.clipboardSettings?.collectImages = true }
        writeImage()
        monitor.poll(sourceApp: "Preview")
        let item = try XCTUnwrap(store.data.clips.first)
        let image = try XCTUnwrap(item.image)
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(item.sourceApp, "Preview")
        XCTAssertEqual(item.text, "")
        XCTAssertNotNil(ClipboardImage.preview(png, maxPixels: 120))
        XCTAssertEqual(store.clipboardImageData(image), png)
        writeImage()
        monitor.poll()
        XCTAssertEqual(store.data.clips.map(\.id), [item.id])
        let space = store.activeWorkspace
        store.pin(kind: "clip", sourceID: item.id, workspaceID: space.id, group: space.groups[0], size: .medium)
        let savedID = try XCTUnwrap(store.data.cards.first?.sourceID)
        XCTAssertNotEqual(savedID, item.id)
        XCTAssertEqual(store.retainClip(item.id), savedID)
        board.clearContents()
        board.setData(try bitmap(.tiff), forType: .tiff)
        let tiffID = try XCTUnwrap(store.captureClipboard(board))
        let tiff = try XCTUnwrap(store.data.clips.first?.image)
        XCTAssertNotEqual(tiff.id, image.id)
        XCTAssertNotEqual(tiffID, item.id)
        XCTAssertTrue(store.flush())
        let objects = SyncCodec.objects(store.data)
        XCTAssertNil(objects["clip:" + savedID])
        let key = "layout:" + space.id
        XCTAssertTrue(SyncCodec.dependencies(key: key, payload: objects[key]).isEmpty)
        var incoming = store.data
        try SyncCodec.apply(.make(key: key, parents: [], author: "peer", payload: objects[key]), to: &incoming)
        XCTAssertEqual(incoming.cards, store.data.cards)
        store.clearClipboardHistory()
        XCTAssertTrue(store.flush())
        let reloaded = WorkspaceStore(directory: root)
        XCTAssertNil(reloaded.clipboardImageData(tiff))
        XCTAssertEqual(reloaded.data.clips.map(\.id), [savedID])
        let saved = try XCTUnwrap(reloaded.data.clips.first)
        XCTAssertTrue(reloaded.copyClip(saved, to: board))
        XCTAssertEqual(board.data(forType: .png), png)
        monitor.poll()
        XCTAssertEqual(store.data.clips.count, 1)
        reloaded.update { $0.clips.removeAll() }
        XCTAssertTrue(reloaded.flush())
        XCTAssertNil(WorkspaceStore(directory: root).clipboardImageData(image))
    }

    @MainActor func testHistoryDedupRetentionAndPinnedCopySurviveCleanupAndReload() throws {
        let root = try directory(), store = WorkspaceStore(directory: root)
        let board = NSPasteboard.withUniqueName(); defer { board.releaseGlobally() }
        let now = Date()
        store.setClipboardEnabled(true)
        func capture(_ text: String, date: Date) -> String? {
            board.clearContents(); board.setString(text, forType: .string)
            return store.captureClipboard(board, automatic: true, now: date)
        }
        let id = try XCTUnwrap(capture("keep me", date: now))
        XCTAssertEqual(capture("keep me", date: now.addingTimeInterval(1)), id)
        XCTAssertEqual(store.data.clips.count, 1)
        let space = store.activeWorkspace
        store.pin(kind: "clip", sourceID: id, workspaceID: space.id, group: space.groups[0], size: .medium)
        let savedID = try XCTUnwrap(store.data.cards.first?.sourceID)
        XCTAssertNotEqual(savedID, id)
        XCTAssertEqual(store.retainClip(id), savedID)
        var settings = store.clipboardSettings; settings.maximumCount = 10
        store.update { $0.clipboardSettings = settings }
        for i in 0..<15 { _ = capture("item \(i)", date: now.addingTimeInterval(Double(i + 2))) }
        XCTAssertEqual(store.data.clips.filter { !$0.retained }.count, 10)
        store.cleanupClipboard(now: now.addingTimeInterval(86400 * 2))
        XCTAssertEqual(store.data.clips.map(\.id), [savedID])
        store.clearClipboardHistory(); XCTAssertEqual(store.data.clips.count, 1)
        XCTAssertTrue(store.flush())
        let reloaded = WorkspaceStore(directory: root)
        XCTAssertEqual(reloaded.data.clips.first?.text, "keep me")
        XCTAssertEqual(reloaded.clipboardSettings.maximumCount, 10)
    }
    @MainActor func testRetainedEditingCannotChangeHistoryOriginal() throws {
        let store = WorkspaceStore(directory: try directory())
        let original = ClipboardEntry(title: "原文", text: "copied text", automatic: true)
        store.update { $0.clips = [original] }
        let savedID = try XCTUnwrap(store.retainClip(original.id))
        store.editRetainedClip(original.id, text: "must not change")
        store.editRetainedClip(savedID, title: "片段", text: "edited text")
        XCTAssertEqual(store.data.clips.first { $0.id == original.id }?.text, "copied text")
        XCTAssertEqual(store.data.clips.first { $0.id == savedID }?.text, "edited text")
        let space = store.activeWorkspace
        store.pin(kind: "clip", sourceID: savedID, workspaceID: space.id, group: space.groups[0], size: .medium)
        XCTAssertEqual(store.data.cards.first?.sourceID, savedID)
        store.clearClipboardHistory()
        XCTAssertEqual(store.data.clips.first?.title, "片段")
        XCTAssertTrue(store.flush())
    }
    @MainActor func testV1MigrationBacksUpAndPreservesNotesAndCards() throws {
        let root = try directory(), db = try WorkspaceDatabase(directory: root)
        var old = WorkspaceData(); old.version = 1
        old.notes = [NoteDocument(title: "旧版草稿", text: "{invalid JSON")]
        old.clips = [ClipboardEntry(title: "旧片段", text: "original", retained: true)]
        try db.save(old)
        let store = WorkspaceStore(directory: root)
        XCTAssertFalse(store.isReadOnly)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion)
        XCTAssertEqual(store.data.notes[0].text, "{invalid JSON")
        XCTAssertFalse(store.clipboardSettings.enabled)
        XCTAssertNil(store.data.notes[0].jsonMode)
        let backup = root.appendingPathComponent("workspace-v1-backup.json")
        let original = try VaultRecord(backup).read()
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceData.self, from: original).version, 1)
        store.update { $0.notes[0].mode = .json }
        XCTAssertTrue(store.flush())
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(WorkspaceStore(directory: root).data.notes[0].jsonMode, true)
        XCTAssertEqual(try VaultRecord(backup).read(), original)
        for file in [root.appendingPathComponent(EncryptedVault.filename)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
    }
}
