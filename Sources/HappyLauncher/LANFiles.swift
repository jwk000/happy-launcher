import Foundation
import CryptoKit
import Darwin

enum LANFileRules {
    static let maximumFiles = 100
    static let maximumBytes: Int64 = 10 * 1024 * 1024 * 1024
    static let chunkSize = 131_072
    static func validate(_ files: [LANManifestFile]) throws -> Int64 {
        guard !files.isEmpty, files.count <= maximumFiles, Set(files.map(\.id)).count == files.count else { throw LANError.message("每批需要 1–100 个文件，文件标识不能重复。") }
        var total: Int64 = 0
        for file in files {
            guard UUID(uuidString: file.id) != nil, !file.name.isEmpty, file.name != ".", file.name != "..",
                  file.name.utf8.count <= 240, !file.name.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\0" || $0.isNewline }),
                  file.size >= 0, file.size <= maximumBytes, total <= maximumBytes - file.size,
                  file.sha256.count == 64, file.sha256.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
                throw LANError.message("文件名、大小或校验值无效；每批最多 10 GiB，不接受路径或链接。")
            }
            total += file.size
        }
        return total
    }
    static func uniqueName(_ name: String, used: inout Set<String>) -> String {
        let url = URL(fileURLWithPath: name), ext = url.pathExtension
        let stem = ext.isEmpty ? name : url.deletingPathExtension().lastPathComponent
        var result = name, suffix = 1
        while used.contains(result.precomposedStringWithCanonicalMapping.lowercased()) {
            result = stem + " (\(suffix))" + (ext.isEmpty ? "" : "." + ext); suffix += 1
        }
        used.insert(result.precomposedStringWithCanonicalMapping.lowercased()); return result
    }
}

struct LANPreparedBatch: Sendable {
    let directory: URL
    let files: [LANManifestFile]
    let cache: EncryptedVault

    func chunk(index: Int, offset: Int64) throws -> Data {
        let size = Int64(LANFileRules.chunkSize)
        let start = offset / size
        guard offset < files[index].size, let data = try cache.get(files[index].id + "/"+String(start)),
              data.count == min(size, files[index].size - start * size) else {
            throw LANError.message("加密发送快照缺失。")
        }
        return Data(data.dropFirst(Int(offset % size)))
    }
    // A new local snapshot is allowed to reuse old wire IDs only if every byte matches.
    func matching(_ previous: [LANManifestFile]) throws -> [LANManifestFile] {
        guard previous.count == files.count, zip(previous, files).allSatisfy({
            $0.name == $1.name && $0.size == $1.size && $0.sha256 == $1.sha256
        }) else { throw LANError.message("源文件已改变，无法续传。请恢复原文件或取消任务后重新发送。") }
        return previous
    }
    func verifyPrefix(index: Int, length: Int64, proof: String?) throws {
        var hash = SHA256(), offset: Int64 = 0
        while offset < length {
            try Task.checkCancellation()
            let bytes = try chunk(index: index, offset: offset).prefix(Int(length - offset))
            hash.update(data: bytes)
            offset += Int64(bytes.count)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == proof else {
            throw LANError.message("对端的临时文件校验失败，请取消后重新发送。")
        }
    }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }
    static func prepare(_ urls: [URL], under cache: URL, staged: URL? = nil) throws -> LANPreparedBatch {
        guard !urls.isEmpty, urls.count <= LANFileRules.maximumFiles else { throw LANError.message("请选择 1–100 个普通文件；文件夹请先压缩。") }
        let folder = cache.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var files: [LANManifestFile] = [], total: Int64 = 0
        do {
            let storage = try EncryptedVault.transient(folder)
            try storage.transaction {
                for url in urls {
                    try Task.checkCancellation()
                    let payload: Data?
                    let fd: Int32
                    var before = stat()
                    let size: Int64
                    if let staged, url.deletingLastPathComponent().standardizedFileURL.path == staged.standardizedFileURL.path {
                        let bytes = try VaultRecord(url).read()
                        payload = bytes
                        size = Int64(bytes.count)
                        fd = -1
                    } else {
                        payload = nil
                        fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                        guard fd >= 0 else { throw LANError.message("无法读取文件或文件是链接：\(url.lastPathComponent)") }
                        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
                            close(fd); throw LANError.message("仅支持普通文件。")
                        }
                        size = before.st_size
                    }
                    defer { if fd >= 0 { close(fd) } }
                    guard size >= 0, size <= LANFileRules.maximumBytes - total else { throw LANError.message("每批最多 10 GiB。") }
                    total += size
                    var manifest = LANManifestFile(name: url.lastPathComponent, size: size, sha256: String(repeating: "0", count: 64))
                    _ = try LANFileRules.validate([manifest])
                    var hash = SHA256(), copied = 0
                    while copied < size {
                        try Task.checkCancellation()
                        let count = min(LANFileRules.chunkSize, Int(size) - copied)
                        var bytes: Data
                        if let payload {
                            bytes = payload.subdata(in: copied..<(copied + count))
                        } else {
                            bytes = Data(count: count)
                            try bytes.withUnsafeMutableBytes { buffer in
                                var offset = 0
                                while offset < count {
                                    let n = read(fd, buffer.baseAddress!.advanced(by: offset), count - offset)
                                    if n < 0 && errno == EINTR { continue }
                                    guard n > 0 else { throw LANError.message("无法读取完整发送文件。") }
                                    offset += n
                                }
                            }
                        }
                        hash.update(data: bytes)
                        try storage.put(bytes, manifest.id + "/" + String(copied / LANFileRules.chunkSize))
                        copied += count
                    }
                    if fd >= 0 {
                        var after = stat()
                        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
                              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
                            throw LANError.message("准备期间源文件发生变化，请重试。")
                        }
                    }
                    manifest.sha256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    files.append(manifest)
                }
                _ = try LANFileRules.validate(files)
            }
            return LANPreparedBatch(directory: folder, files: files, cache: storage)
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
    }
}

// Crash recovery for the gap between publishing the directory and committing the receipt.
// Only the exact staging directory we verified can become a completed transfer.
struct LANPublication: Codable, Equatable, Sendable {
    let directoryName: String
    let inode: UInt64

    init(staging: URL, destination: URL) throws {
        var info = stat()
        guard lstat(staging.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw LANError.message("接收目录已改变，无法发布。")
        }
        directoryName = destination.lastPathComponent
        inode = info.st_ino
    }

    func recover(staging: URL, manifest: [LANManifestFile]) throws -> [String]? {
        var info = stat()
        let root = staging.deletingLastPathComponent()
        guard lstat(staging.path, &info) != 0, errno == ENOENT,
              directoryName.hasPrefix("HappyLauncher-"), !directoryName.contains("/"), !directoryName.contains("\0"),
              root.resolvingSymlinksInPath().standardizedFileURL.path == root.path else { return nil }
        let directory = root.appendingPathComponent(directoryName)
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_ino == inode else { return nil }
        _ = try LANFileRules.validate(manifest)
        var used: Set<String> = []
        let names = manifest.map { LANFileRules.uniqueName($0.name, used: &used) }
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard Set(names) == Set(entries) else { return nil }
        var paths: [String] = []
        for (name, item) in zip(names, manifest) {
            let path = directory.appendingPathComponent(name).path
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_nlink == 1, info.st_size == item.size else { return nil }
            var hash = SHA256()
            while let bytes = try file.read(upToCount: LANFileRules.chunkSize), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == item.sha256.lowercased() else { return nil }
            paths.append(path)
        }
        return paths
    }
}

actor LANIncomingBatch {
    let manifest: [LANManifestFile]
    let staging: URL
    let destination: URL
    private var names: [String] = []
    private var index = 0
    private var offset: Int64 = 0
    private var received: Int64 = 0
    private var hash = SHA256()
    private var handle: FileHandle?
    private var committed = false
    private var cancelled = false

    init(files: [LANManifestFile], parent: URL, transferID: String, resuming: Bool = false) throws {
        let total = try LANFileRules.validate(files)
        guard UUID(uuidString: transferID) != nil else { throw LANError.message("传输标识无效。") }
        let root = parent.resolvingSymlinksInPath().standardizedFileURL
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory), directory.boolValue else { throw LANError.message("接收目录不存在。") }
        let free = (try FileManager.default.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard resuming || free >= total + 16 * 1024 * 1024 else { throw LANError.message("接收目录磁盘空间不足。") }
        manifest = files
        staging = root.appendingPathComponent(".HappyLauncher-\(transferID).partial")
        destination = root.appendingPathComponent("HappyLauncher-" + Date().formatted(.iso8601.year().month().day().dateSeparator(.dash)) + "-" + transferID.prefix(8))
        if resuming {
            var info = stat()
            guard lstat(staging.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                throw LANError.message("原接收目录丢失或已被替换，请取消后重新发送。")
            }
        } else {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var used: Set<String> = []
        names = files.map { LANFileRules.uniqueName($0.name, used: &used) }
    }
    // Reconstruct the cursor from persisted bytes, including a block whose ACK was lost.
    // Reject holes, extra entries, links and corruption before advertising any offset.
    func restore() throws -> (Int64, String?) {
        let entries = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        guard entries.count <= names.count, Set(entries) == Set(names.prefix(entries.count)) else {
            throw LANError.message("接收临时目录的内容已改变。")
        }
        for item in 0..<entries.count {
            let path = staging.appendingPathComponent(names[item]).path
            let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw LANError.message("无法打开续传文件。") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == getuid(), info.st_size <= manifest[item].size,
                  item == entries.count - 1 || info.st_size == manifest[item].size else {
                throw LANError.message("接收临时文件类型或长度无效。")
            }
            handle = file
            while let data = try file.read(upToCount: LANFileRules.chunkSize), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
                offset += Int64(data.count)
                received += Int64(data.count)
            }
            guard offset == info.st_size else { throw LANError.message("校验期间临时文件发生变化。") }
            if offset == manifest[item].size { try finishFile() }
        }
        let free = (try FileManager.default.attributesOfFileSystem(forPath: staging.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard free >= (try LANFileRules.validate(manifest)) - received + 16 * 1024 * 1024 else {
            throw LANError.message("接收目录磁盘空间不足。")
        }
        return (received, offset == 0 ? nil : hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
    private func openNext() throws {
        while index < manifest.count, handle == nil {
            let path = staging.appendingPathComponent(names[index]).path
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LANError.message("无法创建接收临时文件。") }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            if manifest[index].size == 0 { try finishFile() } else { break }
        }
    }
    private func finishFile() throws {
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == manifest[index].sha256.lowercased() else { throw LANError.message("SHA-256 校验失败，未发布接收文件。") }
        try handle?.synchronize(); try handle?.close(); handle = nil
        index += 1; offset = 0; hash = SHA256()
    }
    func append(fileID: String, at position: Int64, data: Data) throws -> Int64 {
        guard !committed, !cancelled else { throw LANError.message("传输已经结束。") }
        try openNext()
        guard index < manifest.count, manifest[index].id == fileID, position == offset,
              !data.isEmpty, data.count <= LANFileRules.chunkSize, Int64(data.count) <= manifest[index].size - offset else { throw LANError.message("文件块顺序或大小不正确。") }
        try handle?.write(contentsOf: data); hash.update(data: data)
        offset += Int64(data.count); received += Int64(data.count)
        if offset == manifest[index].size { try finishFile() } else { try handle?.synchronize() }
        return received
    }
    func preparePublication() throws -> LANPublication {
        guard !committed, !cancelled else { throw LANError.message("接收任务已结束。") }
        try openNext()
        guard index == manifest.count else { throw LANError.message("文件尚未完整接收。") }
        return try LANPublication(staging: staging, destination: destination)
    }
    func finish() throws -> [String] {
        guard !committed, !cancelled else { throw LANError.message("重复提交接收批次。") }
        try openNext()
        guard index == manifest.count else { throw LANError.message("文件尚未完整接收。") }
        // A unique batch directory is published in one rename, without replacing existing user files.
        try FileManager.default.moveItem(at: staging, to: destination)
        #if TRANSFER_PROBE
        if ProcessInfo.processInfo.environment["HL_FAULT"] == "published" { _exit(77) }
        #endif
        committed = true
        return names.map { destination.appendingPathComponent($0).path }
    }
    func cancel(keepPartial: Bool = false) -> [String]? {
        try? handle?.close(); handle = nil
        if committed { return names.map { destination.appendingPathComponent($0).path } }
        cancelled = true
        if !keepPartial { try? FileManager.default.removeItem(at: staging) }
        return nil
    }
}
