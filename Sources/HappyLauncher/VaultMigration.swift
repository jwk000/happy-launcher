import Foundation
import SQLite3
import CryptoKit

// Existing URLs are logical record identifiers only. No directories or sidecar files are created.
struct VaultRecord: Sendable {
    let root: URL
    let name: String
    init(_ url: URL) {
        let parts = url.pathComponents
        let containers = ["continuous-goals", "scene-images", "voice-journal", "sync-partials", "handoff-outbox"]
        let start: Int
        if parts.count >= 3 && containers.contains(parts[parts.count - 2]) && (url.pathExtension != "json" || url.lastPathComponent == "goals.json") {
            start = parts.count - 2
        } else if parts.count >= 4 && containers.contains(parts[parts.count - 3]) && UUID(uuidString: parts[parts.count - 2]) != nil {
            start = parts.count - 3
        } else { start = parts.count - 1 }
        root = URL(fileURLWithPath: NSString.path(withComponents: Array(parts.prefix(start))), isDirectory: true)
        name = parts[start...].joined(separator: "/")
    }
    func read() throws -> Data {
        guard let bytes = try EncryptedVault.open(root).get(name) else { throw WorkspaceError.message("加密记录不存在。") }
        return bytes
    }
    func exists() -> Bool {
        // Surface a locked or corrupt store to the decoder instead of allowing an empty overwrite.
        do { return try EncryptedVault.open(root).contains(name) } catch { return true }
    }
    func write(_ data: Data) throws { try EncryptedVault.open(root).put(data, name) }
    func remove() throws { try EncryptedVault.open(root).remove(name) }
}

extension EncryptedVault {
    private struct Receipt: Codable {
        var files = [String: Data]()
        var records = [String: Data]()
    }

    func migrate() throws {
        let fm = FileManager.default
        let marker = "migration.v1"
        let finished = Data([1])
        var receipt = Receipt()
        let previous = try get(marker)
        if previous == finished { return }
        let old = directory.appendingPathComponent("workspace.sqlite")
        let legacyCommands = "commands.json"
        let failure = WorkspaceError.message("旧数据校验失败或仍在变化，已保留原件。请先关闭旧版。")
        func digest(_ url: URL) throws -> Data {
            let info = try fm.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular else { throw failure }
            return Data(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)))
        }
        func save(_ data: Data, _ name: String) throws {
            try put(data, name)
            receipt.records[name] = Data(SHA256.hash(data: data))
        }
        if let previous {
            receipt = try JSONDecoder().decode(Receipt.self, from: previous)
        } else {
            try transaction {
                var state: WorkspaceData?
                if fm.fileExists(atPath: old.path) {
                    guard !["-wal","-journal"].contains(where: { fm.fileExists(atPath: old.path + $0) }) else { throw failure }
                    receipt.files[old.lastPathComponent] = try digest(old)
                    var legacy: OpaquePointer?
                    defer { sqlite3_close(legacy) }
                    guard sqlite3_open_v2(sqlitePath(old), &legacy, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { throw failure }
                    func rows(_ sql: String, _ process: (OpaquePointer) throws -> Void) throws {
                        var stmt: OpaquePointer?
                        guard sqlite3_prepare_v2(legacy, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure }
                        defer { sqlite3_finalize(stmt) }
                        while true {
                            let result = sqlite3_step(stmt)
                            if result == SQLITE_DONE { break }
                            guard result == SQLITE_ROW else { throw failure }
                            try process(stmt)
                        }
                    }
                    try rows("SELECT payload FROM workspace_snapshot WHERE id=1") { row in
                        guard let bytes = sqlite3_column_blob(row, 0) else { throw failure }
                        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
                        state = try WorkspaceDatabase.decode(data)
                        try save(data, "workspace")
                    }
                    try rows("SELECT id,bytes FROM clipboard_images") { row in
                        guard let id = sqlite3_column_text(row, 0), let bytes = sqlite3_column_blob(row, 1) else { throw failure }
                        try save(Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1))), "image/" + String(cString: id))
                    }
                    for clip in state?.clips ?? [] {
                        if let id = clip.image?.id, receipt.records["image/" + id] == nil { throw failure }
                    }
                }
                var names = [legacyCommands, "legacy-commands.json", "legacy-source.txt", "day-planner.json",
                             "handoff-flows.json", "work-scenes.json", "xiaole-memory.json", "xiaole-knowledge.json",
                             "xiaole-skills.json", "xiaole-plugins.json", "continuous-goals/goals.json"]
                names += (1..<WorkspaceData.currentVersion).map { "workspace-v\($0)-backup.json" }
                for folder in ["scene-images", "continuous-goals", "voice-journal", "sync-partials", "handoff-outbox"] {
                    let base = directory.appendingPathComponent(folder)
                    guard fm.fileExists(atPath: base.path) else { continue }
                    guard try base.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw failure }
                    let items = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                    for item in items {
                        if folder == "sync-partials" && item.lastPathComponent.count == 64 ||
                            folder == "voice-journal" && item.pathExtension == "m4a" && UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil {
                            names.append(folder + "/" + item.lastPathComponent)
                        } else if UUID(uuidString: item.lastPathComponent) != nil {
                            guard try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw failure }
                            for file in try fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil) where ["png","txt","json"].contains(file.pathExtension) {
                                names.append([folder,item.lastPathComponent,file.lastPathComponent].joined(separator: "/"))
                            }
                        }
                    }
                }
                for name in names {
                    let file = directory.appendingPathComponent(name)
                    guard fm.fileExists(atPath: file.path) else { continue }
                    receipt.files[name] = try digest(file)
                    let bytes = try Data(contentsOf: file)
                    guard receipt.files[name] == Data(SHA256.hash(data: bytes)) else { throw failure }
                    if name == legacyCommands, state?.syncedCommands == nil {
                        let commands = try JSONDecoder().decode(LauncherConfig.self, from: bytes).commands
                        guard Set(commands.map(\.id)).count == commands.count else { throw failure }
                        var value = state ?? WorkspaceData()
                        value.syncedCommands = commands
                        SyncCodec.recordLocal(&value)
                        try save(JSONEncoder().encode(value), "workspace")
                    }
                    let archive = [legacyCommands, "legacy-commands.json", "legacy-source.txt"].firstIndex(of: name)
                    try save(bytes, archive.map { "archive/import/\($0)" } ?? name)
                }
                try put(JSONEncoder().encode(receipt), marker)
            }
        }
        // Re-read the committed transaction before retiring verified sources. A crash during cleanup
        // resumes from this encrypted receipt. Never import over a newer workspace.
        for (name, expected) in receipt.records {
            guard let bytes = try get(name), expected == Data(SHA256.hash(data: bytes)) else { throw failure }
        }
        for (name, expected) in receipt.files {
            let file = directory.appendingPathComponent(name)
            guard fm.fileExists(atPath: file.path) else { continue }
            guard try digest(file) == expected else { throw failure }
            try fm.removeItem(at: file)
        }
        try put(finished, marker)
    }
}

// External applications and the sound recorder require a URL. Only expose a private,
// short-lived working copy while it is in use, never a second durable data store.
enum TemporaryExchange {
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncher-exchange-" + UUID().uuidString)
    static func folder() throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return root
    }
    static func file(name: String, bytes: Data) throws -> URL {
        let url = try folder().appendingPathComponent(name)
        try PrivateFile.write(bytes, to: url)
        return url
    }
    static func cleanup() { try? FileManager.default.removeItem(at: root) }
}
