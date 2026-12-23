import AppKit
import UniformTypeIdentifiers

/// A session holds values and local references. Only recipes are Codable.
struct HandoffItem: Identifiable, Sendable {
    enum Content: Sendable {
        case text(String), image(ToolImage), file(FileReference)
    }
    var id = UUID()
    let content: Content
    let source: String
    init(_ content: Content, _ source: String) {
        self.content = content; self.source = source
    }
    static func files(_ urls: [URL], source: String) throws -> [Self] {
        try urls.map { Self(.file(try FileReference(url: $0)), source) }
    }
    var label: String {
        switch content {
        case .text(let text): String(text.prefix(80)).split(whereSeparator: \.isNewline).first.map(String.init) ?? "空白文字"
        case .image(let image): image.name
        case .file(let ref): ref.name
        }
    }
    var detail: String {
        switch content {
        case .text(let text): "\(text.utf8.count) 字节"
        case .image(let image): image.dimensions
        case .file(let ref): ref.location
        }
    }
    var kind: HandoffKind {
        switch content {
        case .text: return .text
        case .image: return .image
        case .file(let ref):
            let url = URL(fileURLWithPath: ref.location, isDirectory: false)
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) { return .pictureFile }
            return .file
        }
    }
    func image() throws -> ToolImage {
        switch content {
        case .image(let image): return image
        case .file(let ref): return try ToolImage.load(ref.resolvedURL())
        default: throw WorkspaceError.message("需要图片。")
        }
    }
    func file() throws -> URL {
        guard case .file(let ref) = content else { throw WorkspaceError.message("需要本机文件或目录。") }
        return try ref.resolvedURL()
    }
    static func checked(_ values: [Self]) throws -> [Self] {
        guard !values.isEmpty, values.count <= 100 else { throw WorkspaceError.message("请选择 1 到 100 项内容。") }
        var pixels = 0, bytes = 0
        for value in values {
            switch value.content {
            case .image(let image): pixels += image.width * image.height
            case .text(let text):
                guard text.utf8.count <= TextRule.limit else { throw WorkspaceError.message("单份文字上限为 4 MiB。") }
                bytes += text.utf8.count
            default: break
            }
        }
        guard pixels <= 64_000_000, bytes <= 16_777_216 else {
            throw WorkspaceError.message("接力盘最多容纳 6400 万像素的图片和 16 MiB 文字。请移除部分内容。")
        }
        return values
    }
}

enum HandoffKind: Sendable {
    case text, image, pictureFile, file
    var isImage: Bool { self == .image || self == .pictureFile }
    var isFile: Bool { self == .file || self == .pictureFile }
}
enum HandoffOp: String, Codable, CaseIterable, Sendable {
    case keep = "保留输入副本", diffReport = "双图差异报告"
    case ocr = "图片识字", read = "读取 UTF-8 文件", paths = "提取路径", names = "提取文件名"
    case join = "合并文字", report = "整理来源记录", text = "文本转换", resize = "缩小图片", diff = "像素差异图"
}
struct HandoffStep: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var op: HandoffOp
    var rule = TextOperation.unique
    var pattern = ""
    var replacement = ""
    var ignoreCase = false
    var edge = 1280
    var title: String {
        switch op {
        case .text: rule.rawValue
        case .resize: "缩小至 \(edge) px"
        default: op.rawValue
        }
    }
    func output(_ kinds: [HandoffKind]) throws -> [HandoffKind] {
        let onePerInput = Array(repeating: HandoffKind.text,count:kinds.count)
        switch op {
        case .keep: return kinds
        case .read, .paths, .names:
            guard kinds.allSatisfy(\.isFile) else { throw WorkspaceError.message("仅接受文件引用。") }
            return onePerInput
        case .ocr, .resize, .diff, .diffReport:
            guard kinds.allSatisfy(\.isImage) else { throw WorkspaceError.message("请选择图片或图片文件。") }
            if op == .diff || op == .diffReport {
                guard kinds.count == 2 else { throw WorkspaceError.message("差异图需要两张图片。") }
                return op == .diff ? [.image] : [.text]
            }
            if op == .ocr { return onePerInput }
            guard (1...32000).contains(edge) else { throw WorkspaceError.message("最长边应为 1 到 32000 像素。") }
            return Array(repeating:.image,count:kinds.count)
        case .text, .join:
            guard kinds.allSatisfy({ $0 == .text }) else { throw WorkspaceError.message("需要文字，可先识字或读取文件。") }
            if op == .join { return [.text] }
            if rule.compares {
                guard kinds.count == 2 else { throw WorkspaceError.message("比较需要两份文字。") }
                return [.text]
            }
            return onePerInput
        case .report: return [.text]
        }
    }

    func apply(_ input: [HandoffItem]) throws -> [HandoffItem] {
        _ = try output(input.map(\.kind))
        func text(_ item: HandoffItem) -> String {
            if case .text(let t) = item.content { return t }
            return ""
        }
        if op == .report {
            let record = try input.map { item in
                let body: String
                switch item.content {
                case .text(let t): body = t
                case .image(let image): body = "\(image.name) · \(image.dimensions)\n" + (try image.recognize())
                case .file: body = try item.file().path
                }
                return "【\(item.source)】\n" + body
            }.joined(separator:"\n\n")
            return try HandoffItem.checked([.init(.text(record),title)])
        }
        if op == .join {
            return try HandoffItem.checked([.init(.text(input.map(text).joined(separator:"\n")),title)])
        }
        if op == .keep { return input.map { HandoffItem($0.content,$0.source) } }
        if op == .diff || op == .diffReport {
            let result = try PixelDiff.compare(input[0].image(),input[1].image(),tolerance:0)
            if op == .diffReport {
                let bounds = result.bounds.map { "x \(Int($0.minX))，y \(Int($0.minY)) · \(Int($0.width)) × \(Int($0.height))" } ?? "无"
                let report = "核对图片差异 · \(input[0].label) 与 \(input[1].label)\n\(result.summary)\n差异范围 · \(bounds)\n原始像素左上对齐 · 通道容差 0"
                return [.init(.text(report),title)]
            }
            return [.init(.image(result.image),result.summary)]
        }
        var result: [HandoffItem] = []
        for item in input {
            try Task.checkCancellation()
            let next: HandoffItem.Content
            switch op {
            case .read: next = .text(try TextTools.read(item.file()))
            case .paths: next = .text(try item.file().path)
            case .names: next = .text(try item.file().lastPathComponent)
            case .ocr:
                let body = try item.image().recognize()
                guard !body.isEmpty else { throw WorkspaceError.message("\(item.label) 没有识别到文字。") }
                next = .text(body)
            case .text:
                let transform = TextRule(operation:rule,pattern:pattern,replacement:replacement,
                                         ignoreCase:ignoreCase,other:rule.compares ? text(input[1]) : "")
                next = .text(try transform.process(text(item)))
            case .resize:
                let image = try item.image()
                next = .image(try ToolImage.load(image.encoded(longest:edge), name:image.name))
            default: throw WorkspaceError.message("不支持该步骤。")
            }
            result.append(.init(next,title + " · " + String(item.source.prefix(50))))
            _ = try HandoffItem.checked(result)
            if op == .text && rule.compares { break }
        }
        return result
    }
}

enum HandoffDestination: String, Codable, CaseIterable, Sendable {
    case todo = "新建待办", tray = "结果放回接力盘", copy = "复制到剪贴板", note = "新建便签", text = "打开文本工具"
    case image = "标注图片", pin = "桌面贴图", compare = "图片比较", files = "文件或目录比较"
    case batch = "加入批量文件", command = "填入命令参数", device = "准备发送到设备"
    func check(_ kinds: [HandoffKind]) throws {
        let text = kinds.allSatisfy { $0 == .text }, images = kinds.allSatisfy(\.isImage), refs = kinds.allSatisfy(\.isFile)
        switch self {
        case .tray, .device: break
        case .copy:
            guard text || refs || kinds.count == 1 else { throw WorkspaceError.message("可复制多段文字、多个文件，或单张贴图。") }
        case .note,.text,.todo:
            guard text else { throw WorkspaceError.message("需要文字，可先添加识字、读取文件或整理来源记录。") }
        case .image,.pin,.compare:
            let expected = self == .compare ? 2 : 1
            guard images, kinds.count == expected else { throw WorkspaceError.message("请选择 \(expected) 张图片。") }
        case .batch,.files:
            guard refs && (self == .batch || kinds.count == 2) else {
                throw WorkspaceError.message(self == .batch ? "请选择文件或目录。" : "请选择两个文件或两个目录。")
            }
        case .command:
            guard kinds.allSatisfy({ $0 == .text || $0.isFile }) else { throw WorkspaceError.message("命令接受文字或文件路径。") }
        }
    }
}

struct HandoffFlow: Identifiable, Codable, Equatable, Sendable {
    var id = UUID().uuidString
    var name = "新工作流"
    var steps: [HandoffStep] = []
    var destination: HandoffDestination = .tray
    var summary: String { (steps.map(\.title) + [destination.rawValue]).joined(separator: " → ") }
    func duplicate() -> Self {
        var value = self
        value.id = UUID().uuidString
        value.name += " 副本"
        return value
    }
    static let samples: [Self] = [
        .init(id:"ocr",name:"看图摘录",steps:[.init(op:.ocr),.init(op:.join),.init(op:.text,rule:.clean)],destination:.text),
        .init(id:"tidy",name:"整理清单",steps:[.init(op:.join),.init(op:.text,rule:.trim),.init(op:.text,rule:.clean),.init(op:.text)],destination:.tray),
        .init(id:"report",name:"汇总成便签",steps:[.init(op:.report)],destination:.note),
        .init(id:"compare",name:"双图找不同",steps:[.init(op:.diff)],destination:.tray),
        .init(id:"files",name:"复制路径清单",steps:[.init(op:.paths),.init(op:.join)],destination:.copy),
        .init(id:"send",name:"缩图发设备",steps:[.init(op:.resize)],destination:.device)
    ]
    func validate(_ items: [HandoffItem]) throws {
        guard !items.isEmpty else { throw WorkspaceError.message("请先添加并选择内容。") }
        guard steps.count <= 16 else { throw WorkspaceError.message("一个工作流最多 16 步。") }
        guard !steps.isEmpty || destination != .tray else { throw WorkspaceError.message("请添加处理步骤或选择其他去向。") }
        var kinds = items.map(\.kind)
        for (i,step) in steps.enumerated() {
            do { kinds = try step.output(kinds) }
            catch { throw WorkspaceError.message("第 \(i+1) 步 · \(step.title) · \(error.localizedDescription)") }
        }
        try destination.check(kinds)
    }
}
