import AppKit
import XCTest
@testable import HappyLauncher

final class PrivacyTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor func testLegacyAutomaticCollectionRequiresOptInAndNeverBackfills() throws {
        let root = try temporaryDirectory()
        let old = #"{"enabled":true,"maximumCount":45,"maximumDays":2,"excludedBundleIDs":"test.app"}"#
        let store = WorkspaceStore(directory: root)
        let policy = try JSONDecoder().decode(ClipboardSettings.self, from: Data(old.utf8))
        store.update {
            $0.clipboardSettings = policy
            $0.clips = [.init(title: "earlier", text: "keep")]
        }
        XCTAssertTrue(store.flush())
        let reloaded = WorkspaceStore(directory: root)
        XCTAssertFalse(reloaded.clipboardSettings.enabled)
        XCTAssertEqual(reloaded.clipboardSettings.collectImages, false)
        XCTAssertEqual(ClipboardSettings.lifetime, 86400)
        XCTAssertEqual(reloaded.clipboardSettings.maximumCount, 45)
        XCTAssertTrue(reloaded.clipboardSettings.excludes("test.app"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardHistoryMonitor(store: reloaded, pasteboard: board)
        board.setString("not collected", forType: .string)
        monitor.poll()
        reloaded.setClipboardEnabled(true)
        monitor.poll()
        XCTAssertEqual(reloaded.data.clips.map(\.text), ["keep"])
        board.clearContents()
        board.setString("safe text", forType: .string)
        monitor.poll()
        XCTAssertEqual(reloaded.data.clips.map(\.text), ["safe text", "keep"])
        XCTAssertTrue(reloaded.flush())
        XCTAssertTrue(WorkspaceStore(directory: root).clipboardSettings.enabled)
    }

    @MainActor func testSensitiveContentNeverBecomesHistoryOrTitle() throws {
        let store = WorkspaceStore(directory: try temporaryDirectory())
        store.setClipboardEnabled(true)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for value in [
            "glpat-" + String(repeating: "A", count: 20), "sk-proj-abcdefghijklmno",
            "Authorization: Bearer test-only", "-----BEGIN OPENSSH PRIVATE KEY-----",
            "url https://example.invalid/a?access_token=fixture", "账号密码：example",
            "export DB_PASSWORD='not-a-real-secret'", "Cookie: demo=value", "812345",
            "验证码为 123456", "https://test:fake@example.invalid", "eyJabcde.abcde.abc",
            #"{"apiKey":"demo"}"#, "AKIA" + String(repeating: "X", count: 16)
        ] {
            board.clearContents()
            board.setString(value, forType: .string)
            XCTAssertNil(store.captureClipboard(board, automatic: true), value)
            XCTAssertNil(store.captureClipboard(board), value)
        }
        XCTAssertTrue(store.data.clips.isEmpty)
        for value in ["讨论密码管理器的用法", "版本 2.25.0", "let tokenCount = 1", "/tmp/a.swift"] {
            XCTAssertFalse(SensitiveClipboard.matches(value))
        }
    }

    @MainActor func testShareProjectionRejectsUserDefinedFieldsAndUnknownKinds() throws {
        let marker = "fixture-private"
        var state = WorkspaceData()
        state.workspaces[0].name = marker
        state.notes = [.init(title: marker, text: marker)]
        state.clips = [.init(title: marker, text: marker), .init(title: marker, text: marker, retained: true)]
        state.syncedCommands = [.init(id: marker, name: marker, script: marker)]
        state.cards = ["command",marker].map { .init(kind: $0, sourceID: marker, workspaceID: state.workspaces[0].id, group: marker, size: .large) }
        SyncCodec.recordLocal(&state)
        let view = SharedLayout(state, knownKinds: ["command"])
        let bytes = try JSONEncoder().encode(view)
        let string = String(decoding: bytes, as: UTF8.self)
        for key in [marker, state.workspaces[0].id, "syncState", "clips", "notes", "sourceID", "script"] {
            XCTAssertFalse(string.contains(key))
        }
        XCTAssertEqual(view.workspaces[0].map(\.kind), ["command", "unknown"])
        XCTAssertEqual(view.workspaces[0].first?.size, .large)
        XCTAssertTrue(FeatureRegistry.builtins().features.contains { $0.id == .privacy })
    }

    @MainActor func testGlobalAudioWaitsForConsentAndCancellationDiscardsPendingData() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let d = Dictation(pasteboard: board, transcribe: { _ in XCTFail("unexpected upload"); return "" })
        d.submit(Data([1]))
        XCTAssertEqual(d.phase, .awaitingUpload)
        d.toggle()
        d.retry()
        XCTAssertEqual(d.phase, .awaitingUpload)
        d.cancel()
        d.confirmUpload()
        XCTAssertEqual(d.phase, .ready)
        d.localOnly = true
        d.submit(Data([2]))
        d.confirmUpload()
        await Task.yield()
        XCTAssertEqual(d.phase, .ready)
    }

    func testPrivacyOverridesIndividualCloudPermissions() throws {
        let domain = "PrivacyTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        prefs.set(true, forKey: Privacy.denyAudio)
        XCTAssertThrowsError(try Privacy.check(.audio, defaults: prefs))
        XCTAssertNoThrow(try Privacy.check(.ai, defaults: prefs))
        prefs.set(false, forKey: Privacy.denyAudio)
        prefs.set(true, forKey: Privacy.denyAI)
        XCTAssertNoThrow(try Privacy.check(.audio, defaults: prefs))
        XCTAssertThrowsError(try Privacy.check(.ai, defaults: prefs))
        prefs.set(false, forKey: Privacy.denyAI)
        prefs.set(true, forKey: Privacy.mode)
        XCTAssertThrowsError(try Privacy.check(.audio, defaults: prefs))
        XCTAssertThrowsError(try Privacy.check(.ai, defaults: prefs))
    }

    func testPrivateFileOverwriteAndCommandImportAreOwnerOnly() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("input.json")
        try Data("old".utf8).write(to: file)
        try PrivateFile.write(Data(#"{"commands":[]}"#.utf8), to: file)
        let db = try WorkspaceDatabase(directory: root)
        try db.save(WorkspaceData())
        for name in ["input.json", EncryptedVault.filename] {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }
    }
}
