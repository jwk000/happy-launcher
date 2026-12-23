import CryptoKit
import Foundation
import XCTest
@testable import HappyLauncher

final class LocalVaultUnlockTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testEnvelopeBindsAccountAndNeverWritesPlaintext() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let unlock = LocalVaultUnlock(url: try workspace().appendingPathComponent("local"))
        let key = SymmetricKey(size: .bits256)
        let id = UUID().uuidString
        try unlock.save(key, account: id)
        XCTAssertTrue(unlock.load(account: id) == key)
        XCTAssertNil(unlock.load(account: UUID().uuidString))
        let bytes = try Data(contentsOf: unlock.url)
        XCTAssertNil(bytes.range(of: key.withUnsafeBytes { Data($0) }))
        let attrs = try FileManager.default.attributesOfItem(atPath: unlock.url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        try bytes.prefix(12).write(to: unlock.url)
        XCTAssertNil(unlock.load(account: id))
    }

    func testExistingVaultEnrollsOnlyAtLaunchAndRepairsDamagedEnvelope() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let root = try workspace()
        let unlock = LocalVaultUnlock(url: root.appendingPathComponent("local"))
        let marker = Data(UUID().uuidString.utf8)
        try EncryptedVault.open(root).put(marker, "marker")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unlock.url.path))
        func launch() throws {
            let db = try EncryptedVault.open(root, localUnlock: unlock)
            XCTAssertTrue(db.autoUnlockReady)
            XCTAssertEqual(try db.get("marker"), marker)
        }
        try launch()
        let first = try Data(contentsOf: unlock.url)
        try launch()
        XCTAssertEqual(try Data(contentsOf: unlock.url), first)
        try Data("damaged".utf8).write(to: unlock.url)
        try launch()
        XCTAssertNotEqual(try Data(contentsOf: unlock.url), first)
        try launch()
        let unavailable = LocalVaultUnlock(url: root.appendingPathComponent("missing/local"))
        let db = try EncryptedVault.open(root, localUnlock: unavailable)
        XCTAssertFalse(db.autoUnlockReady)
        XCTAssertEqual(try db.get("marker"), marker)
    }

    func testGeneratedRecoveryCodeAndRebindingAfterRestore() throws {
        let root = try workspace()
        let source = try workspace()
        let backup = source.appendingPathComponent("test.hlbackup")
        let unlock = LocalVaultUnlock(url: root.appendingPathComponent("local"))
        let marker = Data(UUID().uuidString.utf8)
        let code = PortableBackup.recoveryCode()
        XCTAssertEqual(code.split(separator: "-").map(\.count), Array(repeating: 5, count: 6))
        XCTAssertTrue(SensitiveClipboard.matches(code))
        try EncryptedVault.open(root, localUnlock: unlock).put(Data("old".utf8), "marker")
        let first = try? Data(contentsOf: unlock.url)
        let db = try EncryptedVault.open(source)
        try db.put(marker, "marker")
        try PortableBackup.export(db, to: backup, password: code)
        XCTAssertThrowsError(try PortableBackup.restore(from: backup, password: PortableBackup.recoveryCode(), into: root))
        XCTAssertEqual(try? Data(contentsOf: unlock.url), first)
        XCTAssertEqual(try EncryptedVault.open(root, localUnlock: unlock).get("marker"), Data("old".utf8))
        try PortableBackup.restore(from: backup, password: code, into: root)
        XCTAssertEqual(try? Data(contentsOf: unlock.url), first)
        for _ in 0..<2 {
            let reopened = try EncryptedVault.open(root, localUnlock: unlock)
            XCTAssertEqual(try reopened.get("marker"), marker)
            if SecureEnclave.isAvailable {
                XCTAssertTrue(reopened.autoUnlockReady)
                XCTAssertNotEqual(try Data(contentsOf: unlock.url), first)
            }
        }
    }
}
