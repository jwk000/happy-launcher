import Foundation

// Work on tokens, never a dictionary: formatting must preserve large numbers, key order and duplicate keys.
struct JSONDocument: Sendable {
    enum Style: Sendable { case punctuation, key, string, number, literal }
    struct Token: Sendable {
        var raw: String
        var range: NSRange
        var style: Style
    }
    struct Issue: Error, LocalizedError, Sendable {
        var message: String
        var offset: Int
        var errorDescription: String? { message }
    }
    var tokens: [Token] = []
    var issue: Issue?
    var duplicateKeys = 0
    static let maximumLength = 262_144

    init(_ text: String) {
        guard text.utf16.count <= Self.maximumLength else {
            issue = Issue(message: "内容超过 256K 字符，已暂停 JSON 分析；原文仍可编辑保存。", offset: 0)
            return
        }
        var parser = Parser(text: text)
        do { try parser.parse() } catch let error as Issue { issue = error }
        catch { issue = Issue(message: error.localizedDescription, offset: 0) }
        tokens = parser.tokens
        duplicateKeys = parser.duplicateKeys
    }

    func status(in text: String) -> String {
        if let issue {
            let prefix = (text as NSString).substring(to: min(issue.offset, (text as NSString).length))
            let lines = prefix.components(separatedBy: "\n")
            return "第 \(lines.count) 行，第 \((lines.last?.utf16.count ?? 0) + 1) 列：\(issue.message)"
        }
        return duplicateKeys == 0 ? "JSON 有效" : "JSON 有效 · \(duplicateKeys) 个重复键，格式化会原样保留"
    }

    func formatted(compact: Bool = false) throws -> String {
        if let issue { throw issue }
        if compact { return tokens.map(\.raw).joined() }
        var result = "", depth = 0
        func newline() { result += "\n" + String(repeating: "  ", count: depth) }
        for (index, token) in tokens.enumerated() {
            let previous = index > 0 ? tokens[index - 1].raw : ""
            let next = index + 1 < tokens.count ? tokens[index + 1].raw : ""
            switch token.raw {
            case "{", "[":
                result += token.raw; depth += 1
                if next != "}" && next != "]" { newline() }
            case "}", "]":
                depth -= 1
                if previous != "{" && previous != "[" { newline() }
                result += token.raw
            case ",": result += ","; newline()
            case ":": result += ": "
            default: result += token.raw
            }
        }
        return result
    }

    private struct Parser {
        let source: NSString
        var units: [UInt16]
        var position = 0
        var cursor = 0
        var tokens: [Token] = []
        var duplicateKeys = 0
        init(text: String) { source = text as NSString; units = Array(text.utf16) }
        func error(_ message: String, at offset: Int? = nil) -> Issue {
            Issue(message: message, offset: offset ?? (cursor < tokens.count ? tokens[cursor].range.location : units.count))
        }
        mutating func parse() throws {
            try tokenize()
            try value(depth: 0)
            guard cursor == tokens.count else { throw error("根值之后有多余内容") }
        }
        mutating func tokenize() throws {
            while position < units.count {
                let c = units[position]
                if [9, 10, 13, 32].contains(c) { position += 1; continue }
                let start = position
                var style: Style = .punctuation
                if [123, 125, 91, 93, 58, 44].contains(c) { position += 1 }
                else if c == 34 {
                    style = .string; position += 1
                    var closed = false
                    while position < units.count {
                        let current = units[position]; position += 1
                        if current == 92 { position = min(position + 1, units.count) }
                        else if current == 34 { closed = true; break }
                    }
                    guard closed else { throw error("字符串缺少结束引号", at: start) }
                } else {
                    while position < units.count && ![9, 10, 13, 32, 123, 125, 91, 93, 58, 44, 34].contains(units[position]) { position += 1 }
                    style = (c == 45 || (48...57).contains(c)) ? .number : .literal
                }
                let range = NSRange(location: start, length: position - start)
                let raw = source.substring(with: range)
                if style == .string {
                    guard (try? JSONDecoder().decode(String.self, from: Data(raw.utf8))) != nil else {
                        throw error("字符串包含无效转义或控制字符", at: start)
                    }
                } else if style == .number {
                    guard raw.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else {
                        throw error("无效的 JSON 数字", at: start)
                    }
                } else if style == .literal && !["true", "false", "null"].contains(raw) {
                    throw error("无效值；JSON 不支持注释或未加引号的文字", at: start)
                }
                tokens.append(Token(raw: raw, range: range, style: style))
            }
        }
        mutating func take(_ raw: String) -> Bool {
            guard cursor < tokens.count && tokens[cursor].raw == raw else { return false }
            cursor += 1; return true
        }
        mutating func require(_ raw: String) throws {
            guard take(raw) else { throw error("需要 \(raw)") }
        }
        mutating func value(depth: Int) throws {
            guard depth < 256 else { throw error("嵌套超过 256 层") }
            guard cursor < tokens.count else { throw error("需要一个 JSON 值") }
            if take("{") {
                if take("}") { return }
                var keys = Set<String>()
                repeat {
                    guard cursor < tokens.count, tokens[cursor].style == .string else { throw error("对象的键必须是字符串") }
                    let key = try JSONDecoder().decode(String.self, from: Data(tokens[cursor].raw.utf8))
                    if !keys.insert(key).inserted { duplicateKeys += 1 }
                    tokens[cursor].style = .key; cursor += 1
                    try require(":"); try value(depth: depth + 1)
                } while take(",")
                try require("}")
            } else if take("[") {
                if take("]") { return }
                repeat { try value(depth: depth + 1) } while take(",")
                try require("]")
            } else {
                guard [.string, .number, .literal].contains(tokens[cursor].style) else { throw error("需要一个 JSON 值") }
                cursor += 1
            }
        }
    }
}
