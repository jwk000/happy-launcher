import Darwin
import Foundation

struct DiskUsage: Sendable, Equatable {
    var bytes: Int64 = 0
    var logical: Int64 = 0
    var files = 0
    var folders = 0

    mutating func add(_ other: Self) {
        bytes += other.bytes
        logical += other.logical
        files += other.files
        folders += other.folders
    }
}

// Keep only the directory tree and the largest files across the scan. A path
// per file would otherwise dominate memory on multi-million-file volumes.
struct DiskFolder: Sendable {
    let name: String
    var usage = DiskUsage()
    var children: [DiskFolder] = []
    var directBytes: Int64 = 0
}

struct DiskEntry: Identifiable, Sendable {
    let path: String
    let name: String
    let usage: DiskUsage
    var folder: DiskFolder?
    var duplicate = false
    var id: String { path }

    static func descending(_ a: Self, _ b: Self) -> Bool {
        if a.usage.bytes != b.usage.bytes { return a.usage.bytes > b.usage.bytes }
        return a.path < b.path
    }
}

struct DiskProgress: Sendable {
    var path = ""
    var usage = DiskUsage()
    var skipped = 0
    var links = 0
    var repeated = 0
}

struct DiskReport: Sendable {
    let root: DiskEntry
    let largest: [DiskEntry]
    let progress: DiskProgress
    let issues: [String]
    let capacity: (total: Int64, free: Int64)?
    fileprivate let hardLinks: [ino_t: String]
    fileprivate let device: dev_t

    func contents(of entry: DiskEntry) throws -> (rows: [DiskEntry], changed: Bool) {
        guard let folder = entry.folder else { return ([], false) }
        var rows = folder.children.map { child in
            DiskEntry(path: DiskScanner.join(entry.path, child.name), name: child.name,
                      usage: child.usage, folder: child)
        }
        var usage = DiskUsage()
        for child in folder.children { usage.add(child.usage) }
        var changed = false
        try DiskScanner.read(entry.path, device: device, issue: { _, _ in changed = true }) { name, info, _ in
            guard info.st_mode & S_IFMT == S_IFREG else { return }
            let path = DiskScanner.join(entry.path, name)
            let duplicate = info.st_nlink > 1 && hardLinks[info.st_ino].map { $0 != path } == true
            let size = DiskScanner.size(info, duplicate: duplicate)
            usage.add(size)
            rows.append(DiskEntry(path: path, name: name, usage: size, duplicate: duplicate))
        }
        try Task.checkCancellation()
        rows.sort(by: DiskEntry.descending)
        return (rows, changed || usage.bytes != folder.usage.bytes || usage.logical != folder.usage.logical
                || usage.files != folder.usage.files)
    }
}

final class DiskScanner {
    private var progress = DiskProgress()
    private var issues: [String] = []
    private var hardLinks: [ino_t: String] = [:]
    private var largest: [DiskEntry] = []
    private let device: dev_t
    private let root: String
    private var lastUpdate = ContinuousClock.now
    private let update: @Sendable (DiskProgress) -> Void

    private init(root: String, device: dev_t, update: @escaping @Sendable (DiskProgress) -> Void) {
        self.root = root
        self.device = device
        self.update = update
    }

    static func scan(_ url: URL, update: @escaping @Sendable (DiskProgress) -> Void = { _ in }) throws -> DiskReport {
        try Task.checkCancellation()
        let path = url.path
        var info = stat()
        guard url.isFileURL, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw WorkspaceError.message("请选择可访问的磁盘或文件夹。\n\(path)")
        }
        let scanner = DiskScanner(root: path, device: info.st_dev, update: update)
        let name = path == "/" ? "启动磁盘" : url.lastPathComponent
        let tree = try scanner.walk(path, name: name, depth: 0)
        try Task.checkCancellation()
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path)
        var capacity: (Int64, Int64)?
        if let total = attributes?[.systemSize] as? NSNumber, let free = attributes?[.systemFreeSize] as? NSNumber {
            capacity = (total.int64Value, free.int64Value)
        }
        return DiskReport(root: DiskEntry(path: path, name: name, usage: tree.usage, folder: tree),
                          largest: scanner.largest, progress: scanner.progress, issues: scanner.issues, capacity: capacity,
                          hardLinks: scanner.hardLinks, device: info.st_dev)
    }

    static func join(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }

    fileprivate static func size(_ info: stat, duplicate: Bool) -> DiskUsage {
        // Darwin reports st_blocks in 512-byte units, including for sparse files.
        DiskUsage(bytes: duplicate ? 0 : max(0, info.st_blocks) * 512,
                  logical: duplicate ? 0 : max(0, info.st_size), files: 1)
    }

    private func skip(_ path: String, _ reason: String) {
        progress.skipped += 1
        if issues.count < 20 { issues.append("\(path) · \(reason)") }
    }

    private func walk(_ path: String, name: String, depth: Int, parent: Int32 = AT_FDCWD) throws -> DiskFolder {
        var folder = DiskFolder(name: name)
        try Self.read(path, parent: parent, relative: depth == 0 ? path : name, device: device, issue: skip) { name, info, fd in
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                let childPath = Self.join(path, name)
                // The startup volume also exposes the data volume through firmlinks.
                if self.root == "/" && childPath == "/System/Volumes/Data" { return }
                guard depth < 256 else { self.skip(childPath, "目录层级过深"); return }
                do {
                    let child = try self.walk(childPath, name: name, depth: depth + 1, parent: fd)
                    folder.children.append(child)
                    folder.usage.add(child.usage)
                    folder.usage.folders += 1
                    self.progress.usage.folders += 1
                } catch is CancellationError { throw CancellationError() }
                catch { self.skip(childPath, error.localizedDescription) }
            case S_IFREG:
                var duplicate = false
                if info.st_nlink > 1 {
                    if self.hardLinks[info.st_ino] == nil { self.hardLinks[info.st_ino] = Self.join(path, name) }
                    else { duplicate = true; self.progress.repeated += 1 }
                }
                let size = Self.size(info, duplicate: duplicate)
                folder.usage.add(size)
                folder.directBytes += size.bytes
                self.progress.usage.add(size)
                if size.bytes > 0 && (self.largest.count < 100 || size.bytes > self.largest[99].usage.bytes) {
                    let file = DiskEntry(path: Self.join(path, name), name: name, usage: size)
                    let index = self.largest.firstIndex { DiskEntry.descending(file, $0) } ?? self.largest.count
                    self.largest.insert(file, at: index)
                    if self.largest.count > 100 { self.largest.removeLast() }
                }
            case S_IFLNK: self.progress.links += 1
            default: break
            }
            let now = ContinuousClock.now
            if now - self.lastUpdate >= .milliseconds(160) {
                self.lastUpdate = now
                self.progress.path = path
                self.update(self.progress)
            }
        }
        folder.children.sort { $0.usage.bytes > $1.usage.bytes }
        return folder
    }

    // Descriptor-relative traversal avoids resolving the whole path for each
    // file. Never follow a link, even if a directory is replaced after stat.
    fileprivate static func read(_ path: String, parent: Int32 = AT_FDCWD, relative: String? = nil,
                                 device: dev_t, issue: (String, String) -> Void,
                                 visit: (String, stat, Int32) throws -> Void) throws {
        try Task.checkCancellation()
        let fd = openat(parent, relative ?? path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let stream = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { closedir(stream) }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == device else { throw POSIXError(.EXDEV) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let record = readdir(stream) else {
                if errno != 0 { issue(path, String(cString: strerror(errno))) }
                break
            }
            let name = withUnsafePointer(to: &record.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                let reason = String(cString: strerror(errno))
                issue(join(path, name), reason)
                continue
            }
            guard info.st_dev == device else { continue }
            try visit(name, info, fd)
        }
    }
}
