import Foundation
import CryptoKit
import Security
import SQLite3

private enum VaultKey {
    #if DEBUG
    nonisolated(unsafe) private static let testKeys = NSCache<NSString, NSData>()
    #endif
    static func load(_ account: String, create: Bool, initial: SymmetricKey? = nil) throws -> SymmetricKey {
        let missing = WorkspaceError.message("加密数据库的钥匙串密钥不可用。请恢复原钥匙串，数据库不会被重置。")
        #if DEBUG
        if ProcessInfo.processInfo.processName == "xctest" {
            if create {
                let bytes = (initial ?? SymmetricKey(size: .bits256)).withUnsafeBytes { Data($0) }
                testKeys.setObject(bytes as NSData, forKey: account as NSString)
            }
            guard let bytes = testKeys.object(forKey: account as NSString) else { throw missing }
            return SymmetricKey(data: bytes as Data)
        }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.happyelements.HappyLauncher.vault.v1",
            kSecAttrAccount as String: account
        ]
        if create {
            var add = query
            add[kSecValueData as String] = (initial ?? SymmetricKey(size: .bits256)).withUnsafeBytes { Data($0) }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw missing }
        }
        var read = query
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(read as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data, bytes.count == 32 else { throw missing }
        return SymmetricKey(data: bytes)
    }
}

// SQLite receives only keyed identifiers and authenticated ciphertext. The clear header
// identifies the Keychain item. Transactions never place plaintext in SQLite journals.
final class EncryptedVault: @unchecked Sendable {
    static let filename = "HappyLauncher.sqlite"
    private final class Entry { weak var vault: EncryptedVault? }
    private static let gate = NSLock()
    nonisolated(unsafe) private static var openStores = [String: Entry]()
    static func open(_ directory: URL, localUnlock: LocalVaultUnlock? = nil) throws -> EncryptedVault {
        try gate.withLock {
            let path = directory.resolvingSymlinksInPath().standardizedFileURL.path
            if let found = openStores[path]?.vault { return found }
            let vault = try EncryptedVault(URL(fileURLWithPath: path, isDirectory: true), localUnlock: localUnlock)
            let entry = Entry()
            entry.vault = vault
            openStores = openStores.filter { $0.value.vault != nil }
            openStores[path] = entry
            return vault
        }
    }

    let directory: URL
    let url: URL
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private(set) var autoUnlockReady = false
    private var key: SymmetricKey!
    private var indexKey: SymmetricKey!
    private let invalid = WorkspaceError.message("数据库密钥或内容校验失败，已停止写入。")
    private var failure: WorkspaceError { .message(db.map { String(cString: sqlite3_errmsg($0)) } ?? "加密数据库不可用") }

    static func transient(_ directory: URL) throws -> EncryptedVault {
        try EncryptedVault(directory, transient: true)
    }
    private init(_ directory: URL, transient: Bool = false, localUnlock: LocalVaultUnlock? = nil) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        url = directory.resolvingSymlinksInPath().appendingPathComponent(Self.filename)
        let fresh = !fm.fileExists(atPath: url.path)
        if fresh {
            let fd = Darwin.open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw WorkspaceError.message("无法创建加密数据库。") }
            close(fd)
        }
        do {
            guard sqlite3_open_v2(sqlitePath(url), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { throw failure }
            sqlite3_busy_timeout(db, 4000)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try run("PRAGMA synchronous=FULL")
            try run("PRAGMA secure_delete=ON")
            try run("PRAGMA temp_store=MEMORY")
            if transient {
                guard fresh else { throw invalid }
                key = SymmetricKey(size: .bits256)
                indexKey = SymmetricKey(size: .bits256)
                try run("CREATE TABLE vault(id BLOB PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID")
                return
            }
            let account: String
            let master: SymmetricKey
            if fresh {
                account = UUID().uuidString
                master = try VaultKey.load(account, create: true)
                configure(account, master: master)
                try transaction {
                    try run("CREATE TABLE vault(id BLOB PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID")
                    try run("INSERT INTO vault VALUES(x'00',?)", [Data(account.utf8)])
                    try put(Data("HappyLauncher.v1".utf8), "vault-check")
                }
            } else {
                guard let data = try first("SELECT payload FROM vault WHERE id=x'00'"),
                      let id = String(data: data, encoding: .utf8), UUID(uuidString: id) != nil else { throw invalid }
                account = id
                if let cached = localUnlock?.load(account: id) {
                    master = cached
                    autoUnlockReady = true
                } else {
                    master = try VaultKey.load(id, create: false)
                }
                configure(id, master: master)
                // A restored vault has new local encryption keys. Preserve the original
                // HMAC namespace so unknown records and binary attachments stay addressable.
                if let sealed = try first("SELECT payload FROM vault WHERE id=x'01'") {
                    let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: Data([1]))
                    guard raw.count == 32 else { throw invalid }
                    indexKey = SymmetricKey(data: raw)
                }
            }
            guard try get("vault-check") == Data("HappyLauncher.v1".utf8) else { throw invalid }
            if let localUnlock, !autoUnlockReady {
                try? localUnlock.save(master, account: account)
                autoUnlockReady = localUnlock.load(account: account) == master
            }
        } catch {
            sqlite3_close(db); db = nil
            if fresh { try? fm.removeItem(at: url) }
            throw error
        }
        try migrate()
    }

    private func configure(_ account: String, master: SymmetricKey) {
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data(account.utf8), info: Data(purpose.utf8), outputByteCount: 32)
        }
        key = derive("payload-v1")
        indexKey = derive("index-v1")
    }
    deinit { sqlite3_close(db) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            try run("BEGIN IMMEDIATE")
            do {
                let result = try body()
                try run("COMMIT")
                return result
            } catch { try? run("ROLLBACK"); throw error }
        }
    }
    private func run(_ sql: String, _ args: [Data] = []) throws {
        _ = try first(sql, args)
    }
    private func first(_ sql: String, _ args: [Data] = []) throws -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw failure }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() {
            let code = arg.withUnsafeBytes {
                sqlite3_bind_blob64(stmt, Int32(i + 1), $0.baseAddress, UInt64($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard code == SQLITE_OK else { throw failure }
        }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let bytes = sqlite3_column_blob(stmt, 0) else { throw invalid }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        default: throw failure
        }
    }
    private func id(_ name: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: indexKey))
    }
    func contains(_ name: String) throws -> Bool {
        try lock.withLock { try first("SELECT id FROM vault WHERE id=?", [id(name)]) != nil }
    }
    func get(_ name: String) throws -> Data? {
        try lock.withLock {
            let tag = id(name)
            guard let bytes = try first("SELECT payload FROM vault WHERE id=?", [tag]) else { return nil }
            do { return try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: tag) }
            catch { throw invalid }
        }
    }
    func put(_ data: Data, _ name: String) throws {
        try lock.withLock {
            let tag = id(name)
            guard let bytes = try AES.GCM.seal(data, using: key, authenticating: tag).combined else { throw invalid }
            try run("INSERT OR REPLACE INTO vault VALUES(?,?)", [tag, bytes])
        }
    }
    func remove(_ name: String) throws {
        try lock.withLock { try run("DELETE FROM vault WHERE id=?", [id(name)]) }
    }
    func exportRecords(_ write: (Data) throws -> Void) throws {
        try lock.withLock {
            guard try get("migration.v1") == Data([1]) else { throw invalid }
            try write(indexKey.withUnsafeBytes { Data($0) })
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id,payload FROM vault WHERE id NOT IN (x'00',x'01')", -1, &stmt, nil) == SQLITE_OK else { throw failure }
            defer { sqlite3_finalize(stmt) }
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW, sqlite3_column_bytes(stmt, 0) == 32,
                      let id = sqlite3_column_blob(stmt, 0), let bytes = sqlite3_column_blob(stmt, 1) else { throw invalid }
                let tag = Data(bytes: id, count: 32)
                let box = try AES.GCM.SealedBox(combined: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1))))
                let value = try AES.GCM.open(box, using: key, authenticating: tag)
                try write(tag + value)
            }
        }
    }

    static func importRecords(into staging: URL, index: Data, next: () throws -> Data) throws {
        let vault = try transient(staging)
        let account = UUID().uuidString
        let master = SymmetricKey(size: .bits256)
        vault.configure(account, master: master)
        vault.indexKey = SymmetricKey(data: index)
        try vault.transaction {
            try vault.run("INSERT INTO vault VALUES(x'00',?)", [Data(account.utf8)])
            guard let sealed = try AES.GCM.seal(index, using: vault.key, authenticating: Data([1])).combined else { throw vault.invalid }
            try vault.run("INSERT INTO vault VALUES(x'01',?)", [sealed])
            while true {
                let row = try next()
                if row.isEmpty { break }
                guard row.count >= 32 else { throw vault.invalid }
                let tag = row.prefix(32)
                guard let bytes = try AES.GCM.seal(row.dropFirst(32), using: vault.key, authenticating: tag).combined else { throw vault.invalid }
                try vault.run("INSERT INTO vault VALUES(?,?)", [tag, bytes])
            }
            guard try vault.get("vault-check") == Data("HappyLauncher.v1".utf8),
                  try vault.get("migration.v1") == Data([1]) else { throw vault.invalid }
        }
        guard try VaultKey.load(account, create: true, initial: master) == master else { throw vault.invalid }
    }

    static func install(staging: URL, into directory: URL) throws {
        try gate.withLock {
            let path = directory.resolvingSymlinksInPath().standardizedFileURL.path
            let target = directory.appendingPathComponent(filename)
            let source = staging.appendingPathComponent(filename)
            let sidecars = ["-wal", "-shm", "-journal"]
            guard openStores[path]?.vault == nil,
                  !sidecars.contains(where: { FileManager.default.fileExists(atPath: target.path + $0) }),
                  rename(source.path, target.path) == 0 else {
                throw WorkspaceError.message("无法安全替换数据库，请确认启动器已退出且目录可写。原数据库未更改。")
            }
        }
    }

    func backup(to target: URL) throws {
        try lock.withLock {
            guard sqlitePath(target) != sqlitePath(url) else { throw invalid }
            let copy = target.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(".backup-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: copy) }
            var out: OpaquePointer?
            guard sqlite3_open_v2(sqlitePath(copy), &out, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
                sqlite3_close(out); throw invalid
            }
            defer { sqlite3_close(out) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            guard let task = sqlite3_backup_init(out, "main", db, "main") else { throw invalid }
            let code = sqlite3_backup_step(task, -1)
            guard sqlite3_backup_finish(task) == SQLITE_OK, code == SQLITE_DONE,
                  rename(copy.path, target.path) == 0 else { throw invalid }
        }
    }
}

// Foundation shortens /private/var to /var. SQLite NOFOLLOW checks every component.
func sqlitePath(_ url: URL) -> String {
    guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return url.path }
    defer { free(parent) }
    return String(cString: parent) + "/" + url.lastPathComponent
}
