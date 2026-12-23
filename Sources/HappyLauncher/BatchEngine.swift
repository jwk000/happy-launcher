import Foundation
import CryptoKit
import PDFKit
import Darwin

enum BatchMode: String, CaseIterable, Sendable {
    case rename = "批量重命名", copy = "复制并改名", image = "图片缩放与转码", text = "文本批处理"
    case duplicates = "重复文件检查", manifest = "导出文件清单", zip = "压缩为 ZIP", merge = "合并 PDF", split = "拆分 PDF"
    var renameRule: Bool { self == .rename || self == .copy }
    var combined: Bool { self == .merge || self == .manifest || self == .zip }
}

struct BatchOptions: Equatable, Sendable {
    var mode = BatchMode.rename
    var prefix = ""
    var suffix = ""
    var numbering = false
    var start = 1
    var find = ""
    var replace = ""
    var regex = false
    var jpeg = false
    var longest = 1280
    var quality = 0.88
    var text = TextRule()
    var destination: URL?

    func name(for file: URL, index: Int) throws -> String {
        let stem = file.deletingPathExtension().lastPathComponent
        switch mode {
        case .rename, .copy:
            let value = find.isEmpty ? stem : try TextRule(operation: regex ? .regex : .replace, pattern: find, replacement: replace).process(stem)
            let number = numbering ? String(format: "%03ld", start+index) + "_" : ""
            let ext = file.pathExtension
            return prefix + number + value + suffix + (ext.isEmpty ? "" : "." + ext)
        case .image: return stem + (jpeg ? "-处理.jpg" : "-处理.png")
        case .text: return stem + "-处理." + (file.pathExtension.isEmpty ? "txt" : file.pathExtension)
        case .manifest: return "文件清单.csv"
        case .merge: return "合并.pdf"
        case .zip: return "归档.zip"
        default: return file.lastPathComponent
        }
    }
}

struct BatchSource: Equatable, Sendable {
    let url: URL
    let size: Int64
    let modified: Date
    let inode: UInt64
    let device: UInt64
    init(_ url: URL) throws {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular, let date = info[.modificationDate] as? Date,
              let size = info[.size] as? NSNumber, let id = info[.systemFileNumber] as? NSNumber,
              let device = info[.systemNumber] as? NSNumber else {
            throw WorkspaceError.message("只支持本地普通文件，已跳过文件夹或链接。")
        }
        self.url = url
        self.size = size.int64Value
        modified = date
        inode = id.uint64Value
        self.device = device.uint64Value
    }
    func validate() throws {
        guard try BatchSource(url) == self else { throw WorkspaceError.message("预览后原件发生变化，请重新预览。") }
    }
}

struct BatchItem: Identifiable, Sendable {
    let id = UUID()
    let inputs: [BatchSource]
    let original: URL
    var output: URL?
    var page: Int?
    var detail = ""
    var blocked = false
    var complete = false
    var failed = false
    var runnable: Bool { !complete && !blocked }
}

enum BatchEngine {
    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1024*1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x",$0) }.joined()
    }

    static func plan(_ urls: [URL], options: BatchOptions) throws -> [BatchItem] {
        let fm = FileManager.default
        let mode = options.mode
        var sources = [BatchSource](), items = [BatchItem]()
        var seen = Set<String>()
        for url in urls where seen.insert(url.standardizedFileURL.path).inserted {
            try Task.checkCancellation()
            do { sources.append(try BatchSource(url)) }
            catch { items.append(BatchItem(inputs: [], original: url, detail: error.localizedDescription, blocked: true)) }
        }
        guard !sources.isEmpty else { return items }
        if mode == .duplicates {
            var groups: [String:Int] = [:]
            let sizes = Dictionary(grouping: sources, by: \.size)
            for source in sources {
                try Task.checkCancellation()
                var row = BatchItem(inputs: [source], original: source.url, detail: "未发现重复", complete: true)
                if (sizes[source.size]?.count ?? 0) > 1 {
                    do {
                        let key = try digest(source.url)
                        if let i = groups[key] {
                            row.detail = "重复 · 第 \(i+1) 项相同"
                            items[i].detail = "重复组 · 第 \(i+1) 项"
                        } else { groups[key] = items.count }
                    } catch { row.detail = error.localizedDescription; row.blocked = true }
                }
                items.append(row)
            }
            return items
        }
        if mode.combined && !items.isEmpty { throw WorkspaceError.message("合并任务包含无效文件，请检查输入。") }
        if mode == .zip && Set(sources.map { $0.url.lastPathComponent.lowercased() }).count != sources.count {
            throw WorkspaceError.message("ZIP 内存在同名文件，请先调整名称。")
        }
        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            let url = source.url
            var item = BatchItem(inputs: mode.combined ? sources : [source], original: url)
            do {
                let directory = mode == .rename ? url.deletingLastPathComponent() : options.destination ?? url.deletingLastPathComponent()
                if mode == .split {
                    guard let pdf = PDFDocument(url: url), !pdf.isLocked, (1...2000).contains(pdf.pageCount) else {
                        throw WorkspaceError.message("PDF 无法读取、已加密或超过 2000 页。")
                    }
                    for page in 0..<pdf.pageCount {
                        let name = url.deletingPathExtension().lastPathComponent + String(format: "-%03ld.pdf",page+1)
                        items.append(BatchItem(inputs: [source], original: url, output: directory.appendingPathComponent(name), page: page))
                    }
                    continue
                }
                let name = try options.name(for: url,index: index)
                guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("."), !name.contains("/"),
                      !name.contains(":"), !name.contains("\0"), name.utf8.count <= 255 else {
                    throw WorkspaceError.message("名称无效，禁止写入隐藏文件、跨目录路径或过长名称。")
                }
                let target = directory.appendingPathComponent(name)
                item.output = target
                if mode.combined { item.detail = "\(sources.count) 个输入文件" }
                if mode == .image && !(0...32000).contains(options.longest) {
                    throw WorkspaceError.message("最长边请输入 0 到 32000。")
                }
                if mode == .text {
                    let result = try options.text.process(TextTools.read(url))
                    item.detail = "\(result.utf8.count) 字节 · " + String(result.prefix(55)).replacingOccurrences(of: "\n", with: " ")
                }
                if target.standardizedFileURL.path == url.standardizedFileURL.path {
                    item.detail = "名称未变化"; item.blocked = true
                }
            } catch { item.detail = error.localizedDescription; item.blocked = true }
            items.append(item)
            if mode.combined { break }
        }
        let counts = Dictionary(grouping: items.compactMap(\.output), by: { $0.standardizedFileURL.path.lowercased() })
        for i in items.indices where !items[i].blocked {
            guard let target = items[i].output else { continue }
            if fm.fileExists(atPath: target.path) || counts[target.standardizedFileURL.path.lowercased()]?.count != 1 {
                items[i].detail = "目标已存在或有重名，跳过"
                items[i].blocked = true
            }
        }
        return items
    }

    static func exclusiveMove(_ source: URL, to output: URL) throws {
        guard renamex_np(source.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    static func execute(_ item: BatchItem, options: BatchOptions) async throws -> BatchSource? {
        guard item.runnable, let target = item.output, let first = item.inputs.first else {
            throw WorkspaceError.message("没有可执行的预览。")
        }
        for source in item.inputs { try source.validate() }
        try Task.checkCancellation()
        if options.mode == .rename {
            try exclusiveMove(first.url, to: target)
            return try? BatchSource(target)
        }
        let fm = FileManager.default
        let temp = target.deletingLastPathComponent().appendingPathComponent(".happy-\(UUID().uuidString)." + target.pathExtension)
        defer { try? fm.removeItem(at: temp) }
        switch options.mode {
        case .copy: try fm.copyItem(at: first.url, to: temp)
        case .image:
            let bytes = try ToolImage.load(first.url).encoded(jpeg: options.jpeg, quality: options.quality, longest: options.longest)
            try bytes.write(to: temp, options: .withoutOverwriting)
        case .text:
            let text = try options.text.process(TextTools.read(first.url))
            try Data(text.utf8).write(to: temp,options: .withoutOverwriting)
        case .manifest:
            let csv = ["名称,路径,字节"] + item.inputs.map { source in
                func field(_ value: String) -> String {
                    let text = "=+-@\t\r".contains(value.first ?? " ") ? "'" + value : value
                    return "\"" + text.replacingOccurrences(of: "\"",with: "\"\"") + "\""
                }
                return [field(source.url.lastPathComponent),field(source.url.path),String(source.size)].joined(separator: ",")
            }
            try Data(csv.joined(separator: "\r\n").utf8).write(to: temp,options: .withoutOverwriting)
        case .zip:
            let result = try await ProcessRunner.run(executable: "/usr/bin/zip", arguments: ["-q","-j",temp.path] + item.inputs.map { $0.url.path })
            guard result.exitCode == 0 else { throw WorkspaceError.message("压缩失败 · \(result.output)") }
        case .merge,.split:
            let combined = PDFDocument()
            for source in item.inputs {
                guard let document = PDFDocument(url: source.url), !document.isLocked, document.pageCount > 0 else {
                    throw WorkspaceError.message("无法读取 PDF · " + source.url.lastPathComponent)
                }
                for i in 0..<document.pageCount where item.page == nil || item.page == i {
                    try Task.checkCancellation()
                    guard let page = document.page(at:i), let copy = page.copy() as? PDFPage else { throw WorkspaceError.message("无法复制第 \(i+1) 页。") }
                    combined.insert(copy, at: combined.pageCount)
                }
            }
            guard combined.pageCount > 0, combined.write(to: temp) else { throw WorkspaceError.message("PDF 导出失败。") }
        default: throw WorkspaceError.message("此操作没有输出文件。")
        }
        try Task.checkCancellation()
        for source in item.inputs { try source.validate() }
        try exclusiveMove(temp, to: target)
        return nil
    }
}
