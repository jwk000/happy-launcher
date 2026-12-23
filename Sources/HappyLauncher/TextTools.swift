import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

enum TextOperation: String, Sendable, CaseIterable, Codable {
    case trim = "逐行去首尾空格", clean = "删除空行", unique = "逐行去重", sort = "自然排序", reverse = "倒序排列"
    case number = "添加行号", upper = "大写", lower = "小写", replace = "查找替换", regex = "正则替换"
    case format = "JSON 格式化", compact = "JSON 压缩", csv = "CSV 转 Markdown 表格", tsv = "制表符转 Markdown 表格"
    case encode64 = "Base64 编码", decode64 = "Base64 解码", encodeURL = "URL 编码", decodeURL = "URL 解码"
    case hash = "SHA-256", compare = "文本逐行比较", jsonCompare = "JSON 比较"
    case csvCompare = "CSV 单元格比较", tsvCompare = "制表符单元格比较"
    var compares: Bool { self == .compare || self == .jsonCompare || self == .csvCompare || self == .tsvCompare }
    var replaces: Bool { self == .replace || self == .regex }
}

struct TextRule: Sendable, Equatable {
    var operation: TextOperation = .unique
    var pattern = ""
    var replacement = ""
    var ignoreCase = false
    var other = ""
    static let limit = 4_194_304

    func process(_ input: String) throws -> String {
        guard input.utf8.count <= Self.limit, !operation.compares || other.utf8.count <= Self.limit else {
            throw WorkspaceError.message("单份文本最大为 4 MiB。")
        }
        switch operation {
        case .format, .compact:
            let document = JSONDocument(input)
            if document.issue != nil { throw WorkspaceError.message(document.status(in: input)) }
            return try document.formatted(compact: operation == .compact)
        case .encode64: return Data(input.utf8).base64EncodedString()
        case .decode64:
            guard let data = Data(base64Encoded: input.filter { !$0.isWhitespace }),
                  let decoded = String(data: data, encoding: .utf8) else { throw WorkspaceError.message("输入不是有效的 Base64 UTF-8 文本。") }
            return decoded
        case .encodeURL:
            return input.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
        case .decodeURL:
            guard let decoded = input.removingPercentEncoding else { throw WorkspaceError.message("URL 转义格式不正确。") }
            return decoded
        case .upper: return input.uppercased()
        case .lower: return input.lowercased()
        case .hash: return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        case .replace, .regex:
            guard !pattern.isEmpty else { throw WorkspaceError.message("请填写查找内容。") }
            let literal = operation == .replace
            let expression = try NSRegularExpression(pattern: literal ? NSRegularExpression.escapedPattern(for: pattern) : pattern,
                                                     options: ignoreCase ? [.caseInsensitive] : [])
            let template = literal ? NSRegularExpression.escapedTemplate(for: replacement) : replacement
            let source = input as NSString
            var result = "", offset = 0, overflow = false
            expression.enumerateMatches(in: input, range: NSRange(location: 0, length: source.length)) { match, _, stop in
                guard let match else { return }
                if Task.isCancelled { stop.pointee = true; return }
                result += source.substring(with: NSRange(location: offset, length: match.range.location-offset))
                result += expression.replacementString(for: match, in: input, offset: 0, template: template)
                offset = NSMaxRange(match.range)
                if result.utf8.count > Self.limit * 2 { overflow = true; stop.pointee = true }
            }
            try Task.checkCancellation()
            guard !overflow else { throw WorkspaceError.message("替换结果过大，请缩小处理范围。") }
            return result + source.substring(from: offset)
        case .csv, .tsv: return try Self.table(input, separator: operation == .csv ? "," : "\t")
        case .csvCompare, .tsvCompare:
            let separator: Character = operation == .csvCompare ? "," : "\t"
            let a = try Self.cells(input, separator: separator), b = try Self.cells(other, separator: separator)
            var changes = [String]()
            for row in 0..<max(a.count,b.count) {
                let left = row < a.count ? a[row] : [], right = row < b.count ? b[row] : []
                for column in 0..<max(left.count,right.count) {
                    let old = column < left.count ? left[column] : nil
                    let new = column < right.count ? right[column] : nil
                    if old != new {
                        changes.append("第 \(row+1) 行 · 第 \(column+1) 列\n− \(old ?? "〈缺失〉")\n+ \(new ?? "〈缺失〉")")
                        if changes.count >= 30000 { throw WorkspaceError.message("单元格差异过多，请分段比较。") }
                    }
                }
            }
            return changes.isEmpty ? "内容一致" : changes.joined(separator:"\n\n")
        case .compare, .jsonCompare:
            let a = try operation == .compare ? input : JSONDocument(input).formatted()
            let b = try operation == .compare ? other : JSONDocument(other).formatted()
            let left = Self.lines(a), right = Self.lines(b)
            guard max(left.count,right.count) <= 30000 else { throw WorkspaceError.message("比较最多支持 30,000 行。") }
            var differences: [String] = []
            for i in 0..<max(left.count,right.count) {
                let l = i < left.count ? left[i] : nil, r = i < right.count ? right[i] : nil
                if l != r { differences.append("第 \(i+1) 行\n− \(l ?? "〈缺行〉")\n+ \(r ?? "〈缺行〉")") }
            }
            return differences.isEmpty ? "内容一致" : differences.joined(separator: "\n\n")
        default:
            let newline = input.contains("\r\n") ? "\r\n" : "\n"
            var lines = Self.lines(input)
            let trailing = !input.isEmpty && lines.last == ""
            if trailing { lines.removeLast() }
            switch operation {
            case .trim: lines = lines.map { $0.trimmingCharacters(in: .whitespaces) }
            case .clean: lines.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            case .unique:
                var seen = Set<String>()
                lines = lines.filter { seen.insert($0).inserted }
            case .sort: lines.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            case .reverse: lines.reverse()
            case .number: lines = lines.enumerated().map { "\($0.offset+1). \($0.element)" }
            default: break
            }
            return lines.joined(separator: newline) + (trailing && !lines.isEmpty ? newline : "")
        }
    }
    static func lines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
    }
    static func cells(_ text: String, separator: Character) throws -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], cell = "", quoted = false
        var iterator = text.makeIterator(), count = 0
        while let c = iterator.next() {
            if !quoted && (c == separator || c.isNewline) {
                count += 1
                if count > 250000 { throw WorkspaceError.message("表格超过 25 万个单元格，请分段处理。") }
            }
            if c == "\"" {
                if quoted {
                    var ahead = iterator
                    if ahead.next() == "\"" { cell.append("\""); iterator = ahead; continue }
                    quoted = false
                } else if cell.isEmpty { quoted = true } else { cell.append(c) }
            } else if !quoted && c == separator { row.append(cell); cell = "" }
            else if !quoted && c.isNewline { row.append(cell); rows.append(row); row = []; cell = "" }
            else { cell += c.isNewline ? "\n" : String(c) }
        }
        if quoted { throw WorkspaceError.message("表格中有未闭合的引号。") }
        if !text.isEmpty && text.last?.isNewline == false { rows.append(row + [cell]) }
        guard let columns = rows.first?.count, rows.allSatisfy({ $0.count == columns }) else {
            throw WorkspaceError.message("表格为空或列数不一致。请检查分隔符。")
        }
        return rows
    }
    static func table(_ text: String, separator: Character) throws -> String {
        var rows = try cells(text,separator:separator)
        rows.insert(Array(repeating: "---", count: rows[0].count), at: 1)
        return rows.map { "| " + $0.map { $0.replacingOccurrences(of: "\n",with: "<br>").replacingOccurrences(of: "|",with: "\\|") }.joined(separator: " | ") + " |" }.joined(separator: "\n")
    }
}

@MainActor
final class TextTools: ObservableObject {
    var didProcess: ((HandoffFlow)->Void)?
    private var path = [HandoffStep]()
    private var completed = [HandoffStep]()
    func continueProcessing() {
        guard let value = output else { return }
        let chain = completed
        receive(value)
        path = chain
    }
    @Published var input = "" { didSet { path = []; invalidate() } }
    @Published var rule = TextRule() { didSet { invalidate() } }
    @Published private(set) var output: String?
    @Published private(set) var processing = false
    @Published var notice = ""
    @Published var previous: String?
    private var job: Task<String,Error>?
    private func invalidate() {
        job?.cancel(); processing = false; output = nil; notice = ""
    }
    func receive(_ value: String) {
        if value != input { previous = input.isEmpty ? nil : input; input = value }
    }
    func apply() {
        invalidate()
        processing = true
        let rule = rule, text = input
        let task = Task.detached(priority: .userInitiated) { try rule.process(text) }
        job = task
        Task {
            let result = await task.result
            guard !task.isCancelled else { return }
            processing = false
            switch result {
            case .success(let value):
                completed = []
                if !rule.operation.replaces,!rule.operation.compares,path.count < 16 {
                    completed = path + [.init(op:.text,rule:rule.operation)]
                    if completed.count > 1 { didProcess?(HandoffFlow(steps:completed,destination:.text)) }
                }
                output = value; notice = "完成 · \(value.count) 字符 · \(value.utf8.count) 字节"
            case .failure(let error): notice = error.localizedDescription
            }
        }
    }
    func choose() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { receive(try Self.read(url)) } catch { notice = error.localizedDescription }
    }
    nonisolated static func read(_ url: URL) throws -> String {
        let info = try url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey])
        guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= TextRule.limit else {
            throw WorkspaceError.message("请使用不超过 4 MiB 的 UTF-8 文本文件。")
        }
        let text = try String(contentsOf: url,encoding: .utf8)
        guard !text.contains("\0") else { throw WorkspaceError.message("不支持二进制内容。") }
        return text
    }
    func export() {
        guard let output else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "处理结果.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try output.write(to: url, atomically: true, encoding: .utf8) } catch { notice = error.localizedDescription }
    }
}

struct TextRuleControls: View {
    @Binding var rule: TextRule
    var batch = false
    var body: some View {
        HStack {
            Picker("处理规则", selection: $rule.operation) {
                ForEach(TextOperation.allCases.filter { !batch || !$0.compares }, id: \.self) { Text($0.rawValue) }
            }.frame(width: 258)
            if rule.operation.replaces {
                VoiceTextField("查找", text: $rule.pattern)
                VoiceTextField(rule.operation == .regex ? "替换为 · 支持 $1" : "替换为",text: $rule.replacement)
                Toggle("忽略大小写", isOn: $rule.ignoreCase)
            }
        }
    }
}

struct TextToolsView: View {
    let model: LauncherModel
    @ObservedObject var tools: TextTools
    var body: some View {
        VStack(spacing: 16) {
            ToolsHeading(model: model, section: .textTools, subtitle: "输入与输出分开保留。可将结果用作下一步输入，或复用同一规则批量转换文件。")
            HStack {
                TextRuleControls(rule: $tools.rule)
                Spacer(minLength: 3)
                Button("处理",systemImage: "play.fill") { tools.apply() }.disabled(tools.processing)
                    .buttonStyle(LauncherActionStyle()).keyboardShortcut(.return,modifiers: .command)
            }
            HStack(spacing: 14) {
                VStack(alignment: .leading) {
                    HStack {
                        Text("原文").font(.headline)
                        Spacer()
                        Button("导入…") { tools.choose() }
                        Button("粘贴") {
                            if let text = NSPasteboard.general.string(forType: .string) { tools.receive(text) }
                        }
                        Button("还原") { if let previous = tools.previous { tools.receive(previous) } }.disabled(tools.previous == nil)
                        Button("清空") { tools.receive("") }
                    }.controlSize(.small)
                    editor($tools.input)
                    if tools.rule.operation.compares {
                        Text("对照文本").font(.headline)
                        editor($tools.rule.other)
                    }
                    Text("\(tools.input.count) 字符 · \(tools.input.utf8.count) 字节").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text("结果").font(.headline)
                        Spacer()
                        Button("继续处理") { tools.continueProcessing() }
                        Button("复制") { if let value = tools.output { model.copy(value) } }
                        Button("存便签") {
                            if let value = tools.output { model.manage(.notes,objectID: model.store.createNote(title: tools.rule.operation.rawValue,text: value)) }
                        }.disabled(model.store.isReadOnly)
                        Button("另存…") { tools.export() }
                    }.disabled(tools.output == nil).controlSize(.small)
                    ScrollView {
                        Text(tools.output ?? "处理后的文字会显示在这里").textSelection(.enabled)
                            .font(.body.monospaced()).frame(maxWidth: .infinity,alignment: .leading).padding(12)
                    }.frame(maxWidth: .infinity,maxHeight: .infinity).launcherCard(radius: 11)
                    Text(tools.notice).font(.caption).lineLimit(2).textSelection(.enabled)
                }
            }
            HStack {
                Text("⌘ ↩ 执行 · JSON 比较会统一排版，保留键顺序。").foregroundStyle(.secondary)
                Spacer()
                TextTransferMenu(model: model, toTranslation: true, input: tools.input, output: tools.output ?? "")
                Menu("接力") {
                    Button("原文加入接力盘") { model.handoff.addText(tools.input,source:"文本原文") }.disabled(tools.input.isEmpty)
                    Button("结果加入接力盘") { model.handoff.addText(tools.output ?? "",source:"文本处理结果") }.disabled(tools.output == nil)
                    Button("将规则存为工作流…") {
                        let rule = tools.rule
                        let step = HandoffStep(op:.text,rule:rule.operation,pattern:rule.pattern,replacement:rule.replacement,ignoreCase:rule.ignoreCase)
                        model.handoff.editing = HandoffFlow(name:rule.operation.rawValue,steps:[step])
                        model.manage(.handoff)
                    }
                }.fixedSize()
                Button("将规则用于批量文件…") {
                    model.batch.use(tools.rule); model.manage(.batch)
                }.disabled(tools.rule.operation.compares || model.batch.busy)
            }
        }.padding(24)
    }
    private func editor(_ binding: Binding<String>) -> some View {
        VoiceTextEditor(text: binding).font(.body.monospaced()).padding(8).scrollContentBackground(.hidden)
            .launcherCard(radius: 11)
    }
}


/// Transfer only explicitly selected text. Changing pages alone never starts a translation.
extension LauncherModel {
    func sendText(_ value: String, toTranslation: Bool, replacing: Bool = false) -> Bool {
        guard !value.isEmpty else { return false }
        if toTranslation {
            guard translation.request == nil else { notice = "请先完成或取消当前翻译。"; return false }
            guard replacing || translation.input.isEmpty || translation.input == value else { return false }
            translation.input = value
            section = .translation
        } else {
            guard !textTools.processing else { notice = "请等待文本处理完成。"; return false }
            guard replacing || textTools.input.isEmpty || textTools.input == value else { return false }
            textTools.receive(value)
            section = .textTools
        }
        return true
    }
}

struct TextTransferMenu: View {
    let model: LauncherModel
    let toTranslation: Bool
    let input: String
    let output: String
    @State private var pending: String?
    private var target: String { toTranslation ? "快速翻译" : "文本处理" }

    var body: some View {
        Menu("送到" + target) {
            Button("原文") { transfer(input) }.disabled(input.isEmpty)
            Button(toTranslation ? "处理结果" : "译文") { transfer(output) }.disabled(output.isEmpty)
        }.fixedSize().disabled(input.isEmpty && output.isEmpty)
            .confirmationDialog("替换「\(target)」中的原文？",
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { value in
                Button("替换原文") { _ = model.sendText(value, toTranslation: toTranslation, replacing: true) }
            } message: { _ in Text("目标页已有文字，替换后将清除该页的上次结果。") }
    }

    private func transfer(_ value: String) {
        let existing = toTranslation ? model.translation.input : model.textTools.input
        if !existing.isEmpty && existing != value { pending = value }
        else { _ = model.sendText(value, toTranslation: toTranslation) }
    }
}
