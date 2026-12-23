import CommonCrypto
import CryptoKit
import Foundation

// v1: magic + random salt, then length-prefixed GCM boxes. The first box holds
// the private record index key. Data boxes contain (id, value). A mandatory empty
// final box authenticates the end of the sequence, including the record count.
enum PortableBackup {
    private static let magic = Data("HLBACK01".utf8)
    private static let invalid = WorkspaceError.message("恢复密码错误，或备份文件不完整、已损坏。原数据库未更改。")
    private static let saltSize = 16
    private static let overhead = 12 + 16

    static func recoveryCode() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return (0..<6).map { _ in
            String((0..<5).map { _ in alphabet.randomElement()! })
        }.joined(separator: "-")
    }

    static func validate(_ password: String, confirmation: String) throws {
        guard password.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12,
              password.precomposedStringWithCanonicalMapping.utf8.count <= 1024 else {
            throw WorkspaceError.message("恢复密码至少需要 12 个字符，最长 1024 个 UTF-8 字节。")
        }
        guard password == confirmation else { throw WorkspaceError.message("两次输入的恢复密码不一致。") }
    }

    private static func derive(_ password: String, salt: Data) throws -> SymmetricKey {
        var pass = Data(password.precomposedStringWithCanonicalMapping.utf8)
        let count = pass.count
        guard count > 0, count <= 1024 else { throw invalid }
        var key = Data(count: 32)
        defer { pass.resetBytes(in: pass.indices); key.resetBytes(in: key.indices) }
        let status = key.withUnsafeMutableBytes { out in
            pass.withUnsafeBytes { input in
                salt.withUnsafeBytes { bytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                        input.bindMemory(to: CChar.self).baseAddress, count,
                        bytes.bindMemory(to: UInt8.self).baseAddress, saltSize,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                        out.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw WorkspaceError.message("无法生成备份密钥。") }
        return SymmetricKey(data: key)
    }

    private static func number(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    static func export(_ vault: EncryptedVault, to url: URL, password: String) throws {
        try validate(password, confirmation: password)
        guard url.pathExtension.lowercased() == "hlbackup", sqlitePath(url) != sqlitePath(vault.url) else {
            throw WorkspaceError.message("请选择 .hlbackup 备份文件。")
        }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try derive(password, salt: salt)
        let header = magic + salt
        let temp = url.deletingLastPathComponent().appendingPathComponent(".backup-" + UUID().uuidString)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WorkspaceError.message("无法创建备份，请检查目录权限。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try file.write(contentsOf: header)
        var position: UInt64 = 0
        func write(_ bytes: Data) throws {
            let box = try AES.GCM.seal(bytes, using: key, authenticating: header + number(position))
            guard let combined = box.combined else { throw invalid }
            try file.write(contentsOf: number(UInt64(combined.count)))
            try file.write(contentsOf: combined)
            position += 1
        }
        try vault.exportRecords(write)
        try write(Data())
        try file.synchronize()
        try file.close()
        guard rename(temp.path, url.path) == 0 else { throw WorkspaceError.message("无法保存备份。") }
    }

    // All I/O and validation happen in a private, encrypted staging database.
    // Only the startup path, before any live vault is opened, can install it.
    static func restore(from url: URL, password: String, into directory: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        func read(_ length: Int) throws -> Data {
            guard let data = try file.read(upToCount: length), data.count == length else { throw invalid }
            return data
        }
        let header = try read(magic.count + saltSize)
        guard header.starts(with: magic) else { throw WorkspaceError.message("请选择 HappyLauncher 密码备份（.hlbackup）。") }
        let key = try derive(password, salt: header.suffix(saltSize))
        var position: UInt64 = 0
        func next() throws -> Data {
            let length = try read(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
            let offset = try file.offset()
            // SQLite limits an individual payload to 1 GB. Do not allocate from
            // an unauthenticated length that extends beyond the input file.
            guard offset <= size, length >= overhead, length <= 1_000_000_000 + 32 + overhead,
                  length <= size - offset, position != 0 || length == 32 + overhead else { throw invalid }
            let bytes = try read(Int(length))
            let result: Data
            do {
                result = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key,
                                          authenticating: header + number(position))
            } catch { throw invalid }
            position += 1
            return result
        }
        let index = try next()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = directory.appendingPathComponent(".restore-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try EncryptedVault.importRecords(into: staging, index: index) {
            let value = try next()
            if value.isEmpty {
                guard try file.offset() == size, try file.read(upToCount: 1) == nil else { throw invalid }
            }
            return value
        }
        try verify(staging)
        try EncryptedVault.install(staging: staging, into: directory)
    }

    private static func verify(_ staging: URL) throws {
        let db = try WorkspaceDatabase(directory: staging)
        if let state = try db.load() {
            for id in Set(state.clips.compactMap({ $0.image?.id })) {
                guard try db.vault.contains("image/" + id) else { throw invalid }
            }
        }
        if let bytes = try db.vault.get("preferences") {
            guard try PropertyListSerialization.propertyList(from: bytes, format: nil) is [String: Any] else { throw invalid }
        }
    }
}
