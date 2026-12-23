import AppKit
import XCTest
@testable import HappyLauncher

final class PortableBackupTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPasswordBackupRoundTripWithoutSourceVaultAndReexport() throws {
        let password = "换电脑的独立恢复密码-" + UUID().uuidString
        let marker = "fixture-" + UUID().uuidString
        let blob = Data(repeating: 0x33, count: 2_000_000)
        let source = try folder(), target = try folder(), third = try folder()
        let backup = target.appendingPathComponent("portable.hlbackup")
        let second = target.appendingPathComponent("second.hlbackup")
        let prefs = try PropertyListSerialization.data(fromPropertyList: ["theme": marker], format: .binary, options: 0)
        do {
            let db = try WorkspaceDatabase(directory: source)
            var workspace = WorkspaceData()
            workspace.notes = [NoteDocument(title: marker, text: marker)]
            workspace.clips = [.init(title: marker, text: "yesterday", createdAt: Date().addingTimeInterval(-90000)),
                               .init(title: marker, text: "recent"),
                               .init(title: marker, text: "saved", createdAt: .distantPast, retained: true)]
            try db.save(workspace)
            try db.vault.put(blob, "voice-journal/test")
            try db.vault.put(prefs, "preferences")
            try db.vault.put(Data(), "empty")
            try PortableBackup.export(db.vault, to: backup, password: password)
            try PortableBackup.export(db.vault, to: second, password: password)
        }
        try FileManager.default.removeItem(at: source)
        let bytes = try Data(contentsOf: backup)
        XCTAssertNotEqual(bytes, try Data(contentsOf: second))
        for secret in [password, marker, "voice-journal/test", "SQLite format 3"] {
            XCTAssertNil(bytes.range(of: Data(secret.utf8)))
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try PortableBackup.restore(from: backup, password: password, into: target)
        let newPassword = UUID().uuidString
        do {
            let db = try WorkspaceDatabase(directory: target)
            let loaded = try XCTUnwrap(db.load())
            XCTAssertEqual(loaded.notes.first?.title, marker)
            XCTAssertEqual(loaded.clips.map(\.text), ["recent", "saved"])
            XCTAssertEqual(try db.vault.get("voice-journal/test"), blob)
            XCTAssertEqual(try db.vault.get("empty"), Data())
            XCTAssertEqual(try db.vault.get("preferences"), prefs)
            try db.vault.put(Data(marker.utf8), "after-restore")
            try PortableBackup.export(db.vault, to: second, password: newPassword)
        }
        XCTAssertThrowsError(try PortableBackup.restore(from: second, password: password, into: third))
        try PortableBackup.restore(from: second, password: newPassword, into: third)
        let final = try EncryptedVault.open(third)
        XCTAssertEqual(try final.get("after-restore"), Data(marker.utf8))
        XCTAssertEqual(try final.get("voice-journal/test"), blob)
        XCTAssertNotEqual(try Data(contentsOf: final.url), try Data(contentsOf: target.appendingPathComponent(EncryptedVault.filename)))
    }

    func testFailedRestoreNeverReplacesDestination() throws {
        let source = try folder(), target = try folder()
        let backup = source.appendingPathComponent("test.hlbackup")
        let password = UUID().uuidString
        let vault = try EncryptedVault.open(source)
        try vault.put(Data("new".utf8), "marker")
        XCTAssertThrowsError(try PortableBackup.validate(password, confirmation: password + "x"))
        XCTAssertThrowsError(try PortableBackup.export(vault, to: backup, password: "short"))
        XCTAssertThrowsError(try PortableBackup.export(vault, to: vault.url, password: password))
        try PortableBackup.export(vault, to: backup, password: password)
        let bytes = try Data(contentsOf: backup)
        let destination = target.appendingPathComponent(EncryptedVault.filename)
        try Data("original".utf8).write(to: destination)
        XCTAssertThrowsError(try PortableBackup.restore(from: backup, password: UUID().uuidString, into: target))
        var damaged = bytes
        damaged[bytes.count / 2] ^= 0x80
        for bad in [Data(bytes.dropLast(36)), Data(bytes.dropLast()), bytes + Data([1]), damaged, Data(bytes.prefix(23))] {
            try bad.write(to: backup)
            XCTAssertThrowsError(try PortableBackup.restore(from: backup, password: password, into: target))
            XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [EncryptedVault.filename])
        }
        try bytes.write(to: backup)
        try PortableBackup.restore(from: backup, password: password, into: target)
        let restored = try EncryptedVault.open(target)
        XCTAssertThrowsError(try PortableBackup.restore(from: backup, password: password, into: target))
        XCTAssertEqual(try restored.get("marker"), Data("new".utf8))
    }


    @MainActor func testRolling24HoursEvenWithCollectionOffAndStartupPrunesImages() throws {
        let directory = try folder()
        let db = try WorkspaceDatabase(directory: directory)
        let now = Date()
        let boundary = now.addingTimeInterval(-86400)
        let png = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 4, bitsPerPixel: 32)?.representation(using: .png, properties: [:]))
        let image = try XCTUnwrap(ClipboardImage(bytes: png))
        var state = WorkspaceData()
        state.clips = [
            .init(title: "", text: "", createdAt: boundary, image: image),
            .init(title: "", text: "expires", createdAt: boundary.addingTimeInterval(5)),
            .init(title: "", text: "keep", createdAt: .distantPast, retained: true)
        ]
        db.pendingImages[image.id] = png
        try db.save(state)
        try db.vault.put(JSONEncoder().encode(state), "workspace-v3-backup.json")
        XCTAssertEqual(try db.load(now: now)?.clips.map(\.text), ["expires", "keep"])
        XCTAssertNil(try db.vault.get("image/" + image.id))
        let copy = try XCTUnwrap(db.vault.get("workspace-v3-backup.json"))
        XCTAssertEqual(try WorkspaceDatabase.decode(copy).clips.map(\.text), ["keep"])
        let store = WorkspaceStore(directory: directory)
        XCTAssertFalse(store.clipboardSettings.enabled)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardHistoryMonitor(store: store, pasteboard: board)
        monitor.poll(now: now.addingTimeInterval(4.99))
        XCTAssertEqual(store.data.clips.count, 2)
        monitor.poll(now: now.addingTimeInterval(5))
        XCTAssertEqual(store.data.clips.map(\.text), ["keep"])
        XCTAssertEqual(try WorkspaceDatabase.decode(XCTUnwrap(db.vault.get("workspace"))).clips.map(\.text), ["keep"])
    }
}
