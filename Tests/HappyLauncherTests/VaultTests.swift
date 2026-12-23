import AppKit
import SQLite3
import XCTest
@testable import HappyLauncher

final class VaultTests: XCTestCase {
    private func root() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func sql(_ url: URL, _ statement: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK,
              sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
            throw WorkspaceError.message("test SQLite fixture failed")
        }
    }

    @MainActor func testFullUpgradeRetainsDatabaseOverStaleCommandsAndRestoresFromBackup() throws {
        let dir = try root(), restored = try root()
        let marker = "PRIVATE-TEST-" + UUID().uuidString
        let old = dir.appendingPathComponent("workspace.sqlite")
        var state = WorkspaceData()
        state.syncedCommands = [.init(id: "test", name: marker, script: "echo " + marker)]
        state.clips = [.init(title: marker, text: marker)]
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try sql(old, """
            CREATE TABLE workspace_snapshot(id INTEGER PRIMARY KEY,payload TEXT);
            CREATE TABLE clipboard_images(id TEXT PRIMARY KEY, bytes BLOB);
            INSERT INTO workspace_snapshot VALUES (1,'\(json)');
            INSERT INTO clipboard_images VALUES ('x',CAST('\(marker)' AS BLOB));
            """)
        let voice = "voice-journal/" + UUID().uuidString + ".m4a"
        let image = "scene-images/" + UUID().uuidString + "/" + UUID().uuidString + ".png"
        let members = [voice, image, "day-planner.json", "workspace-v7-backup.json", "continuous-goals/goals.json"]
        for path in members + ["commands.json","legacy-commands.json","legacy-source.txt"] {
            let file = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: file)
        }
        let db = try WorkspaceDatabase(directory: dir)
        XCTAssertEqual(try db.load(), state)
        XCTAssertEqual(db.imageData("x"), Data(marker.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("commands.json").path))
        for path in members {
            let file = dir.appendingPathComponent(path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try VaultRecord(file).read(), Data(marker.utf8))
        }
        let copy = restored.appendingPathComponent(EncryptedVault.filename)
        try db.vault.backup(to: copy)
        for file in [db.url, copy] {
            let data = try Data(contentsOf: file)
            for value in [marker, "commands.json", "day-planner.json", "workspace_snapshot", image] {
                XCTAssertNil(data.range(of: Data(value.utf8)))
            }
        }
        XCTAssertEqual(try WorkspaceDatabase(directory: restored).load(), state)
    }

    func testDamagedAndMissingKeysNeverResetStore() throws {
        for sqlText in ["UPDATE vault SET payload = zeroblob(length(payload)) WHERE id != x'00'",
                        "UPDATE vault SET payload = CAST('\(UUID())' AS BLOB) WHERE id=x'00'"] {
            let dir = try root(), file = dir.appendingPathComponent(EncryptedVault.filename)
            try autoreleasepool { try WorkspaceDatabase(directory: dir).save(WorkspaceData()) }
            try sql(file, sqlText)
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try WorkspaceDatabase(directory: dir))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testRollbackAndRecordAuthentication() throws {
        let dir = try root()
        let vault = try EncryptedVault.open(dir)
        try vault.put(Data("initial".utf8), "test")
        XCTAssertThrowsError(try vault.transaction {
            try vault.put(Data("change".utf8), "test")
            throw WorkspaceError.message("abort")
        })
        XCTAssertEqual(try vault.get("test"), Data("initial".utf8))
        try sql(vault.url, "UPDATE vault SET payload = zeroblob(length(payload)) WHERE id != x'00'")
        XCTAssertThrowsError(try vault.get("test"))
    }

    func testEncryptedPreferencesMigrateAndReopen() throws {
        let dir = try root(), suite = "Test-" + UUID().uuidString
        let old = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { old.removePersistentDomain(forName: suite) }
        let path = "/test/" + UUID().uuidString
        old.set([path], forKey: "search.recent")
        old.set("other", forKey: "unrelated")
        let db = try EncryptedVault.open(dir)
        let prefs = try XCTUnwrap(VaultPreferences(suiteName: suite))
        try prefs.connect(db, legacy: old)
        prefs.set(true, forKey: Privacy.mode)
        XCTAssertNil(old.object(forKey: "search.recent"))
        XCTAssertNil(old.object(forKey: Privacy.mode))
        XCTAssertEqual(old.string(forKey: "unrelated"), "other")
        let next = try XCTUnwrap(VaultPreferences(suiteName: suite + "-2"))
        try next.connect(db)
        XCTAssertEqual(next.stringArray(forKey: "search.recent"), [path])
        XCTAssertThrowsError(try Privacy.check(.ai, defaults: next))
        XCTAssertNil(try Data(contentsOf: db.url).range(of: Data(path.utf8)))
    }

    func testStagedPayloadAndTransferChunksStayEncrypted() throws {
        let dir = try root()
        let text = String(repeating: "example-private-material-", count: 10000)
        let result = try HandoffDraft(items: [.init(.text(text), "test")]).stage(under: dir)
        let folder = try XCTUnwrap(result.folder), url = try XCTUnwrap(result.urls.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let batch = try LANPreparedBatch.prepare(result.urls, under: dir, staged: folder)
        defer { batch.cleanup() }
        let data = Data(text.utf8)
        XCTAssertEqual(try batch.chunk(index: 0, offset: 50), data.subdata(in: 50..<LANFileRules.chunkSize))
        for file in [batch.cache.url,dir.appendingPathComponent(EncryptedVault.filename)] {
            XCTAssertNil(try Data(contentsOf: file).range(of: data.prefix(128)))
        }
        HandoffDraft.discard(folder)
        XCTAssertFalse(VaultRecord(url).exists())
    }
}
