import Foundation

struct LauncherConfig: Codable {
    var commands: [LauncherCommand]
}

struct LauncherCommand: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var description: String?
    var script: String
    var workingDirectory: String?
    var environment: [String: String]?
    var aliases: [String]?
    var kind: CommandKind?
    var parameters: [CommandParameter]?
    var steps: [WorkflowStep]?
    var urlTemplate: String?

    var resolvedKind: CommandKind { kind ?? .shell }

    var cardContent: String {
        switch resolvedKind {
        case .shell: script
        case .quicklink: urlTemplate ?? ""
        case .workflow:
            (steps ?? []).enumerated().map { index, step in
                "# \(index + 1). \(step.name)\n\(step.script)"
            }.joined(separator: "\n\n")
        }
    }
}

enum CommandKind: String, Codable, CaseIterable, Sendable {
    case shell, workflow, quicklink

    var title: String {
        switch self {
        case .shell: "脚本"
        case .workflow: "工作流"
        case .quicklink: "网址"
        }
    }
}

struct CommandParameter: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String = "query"
    var label: String = "关键词"
    var type: ParameterType = .text
    var required: Bool = true
    var defaultValue: String = ""
    var options: [String] = []
}

enum ParameterType: String, Codable, CaseIterable, Sendable {
    case text, password, choice

    var title: String {
        switch self {
        case .text: "文本"
        case .password: "密码"
        case .choice: "下拉选择"
        }
    }
}

struct WorkflowStep: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String = "新步骤"
    var script: String = ""
}

struct CommandInput: Equatable, Sendable {
    var text: String = ""
    var files: [String] = []
    var isEmpty: Bool { text.isEmpty && files.isEmpty }
}

struct CommandValidationError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

enum CommandPreparation {
    static func search(_ commands: [LauncherCommand], query: String) -> [LauncherCommand] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return commands }
        return commands.filter { command in
            let text = ([command.name, command.description ?? ""] + (command.aliases ?? [])).joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }.sorted { lhs, rhs in
            let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let left = (lhs.aliases ?? []).contains { $0.caseInsensitiveCompare(query) == .orderedSame }
            let right = (rhs.aliases ?? []).contains { $0.caseInsensitiveCompare(query) == .orderedSame }
            return left && !right
        }
    }

    static func validate(_ command: LauncherCommand, values: [String: String]) throws {
        var names = Set<String>()
        for parameter in command.parameters ?? [] {
            guard parameter.name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil,
                  !["input", "file", "files"].contains(parameter.name), names.insert(parameter.name).inserted else {
                throw CommandValidationError(message: "参数名必须是唯一的英文字母、数字或下划线，不能以数字开头，也不能使用 input、file、files。")
            }
            let value = values[parameter.name] ?? ""
            if value.contains("\0") {
                throw CommandValidationError(message: "参数不能包含空字符。")
            }
            if parameter.required && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw CommandValidationError(message: "请填写：\(parameter.label)")
            }
            if parameter.type == .choice && !value.isEmpty && !parameter.options.contains(value) {
                throw CommandValidationError(message: "请从列表中选择：\(parameter.label)")
            }
        }
        switch command.resolvedKind {
        case .shell:
            guard !command.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CommandValidationError(message: "请填写脚本。")
            }
        case .workflow:
            guard let steps = command.steps, !steps.isEmpty,
                  steps.allSatisfy({ !$0.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw CommandValidationError(message: "工作流至少需要一个步骤，每一步都需要填写脚本。")
            }
        case .quicklink: break
        }
    }

    static func environment(values: [String: String], input: CommandInput, previousOutput: String = "") -> [String: String] {
        var result = values.reduce(into: [String: String]()) { $0["HL_PARAM_" + $1.key] = $1.value }
        result["HL_INPUT"] = input.text
        result["HL_FILE"] = input.files.first ?? ""
        result["HL_FILES"] = input.files.joined(separator: "\n")
        result["HL_PREVIOUS_OUTPUT"] = previousOutput
        return result
    }

    static func quicklink(_ template: String, values: [String: String], input: CommandInput) throws -> URL {
        var replacements = values
        replacements["input"] = input.text
        replacements["file"] = input.files.first ?? ""
        replacements["files"] = input.files.joined(separator: "\n")
        let pattern = try NSRegularExpression(pattern: "\\{([^{}]+)\\}")
        let matches = pattern.matches(in: template, range: NSRange(template.startIndex..., in: template))
        var result = template
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        for match in matches.reversed() {
            let key = String(template[Range(match.range(at: 1), in: template)!])
            guard let value = replacements[key] else {
                throw CommandValidationError(message: "网址引用了未定义的参数：\(key)")
            }
            result.replaceSubrange(Range(match.range, in: result)!, with: value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }
        guard !result.contains("{"), !result.contains("}"),
              let url = URL(string: result), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw CommandValidationError(message: "请输入有效的 http 或 https 网址。")
        }
        return url
    }
}
