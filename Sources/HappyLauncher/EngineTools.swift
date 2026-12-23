import AppKit
import CryptoKit

enum FieldType: String, Codable, CaseIterable, Sendable {
  case string, integer, boolean, strings
}
enum FieldValue: Codable, Equatable, Sendable {
  case string(String)
  case integer(Int)
  case boolean(Bool)
  case strings([String])
  var type: FieldType {
    switch self {
    case .string: .string
    case .integer: .integer
    case .boolean: .boolean
    case .strings: .strings
    }
  }
  var display: String {
    switch self {
    case .string(let x): x
    case .integer(let x): String(x)
    case .boolean(let x): x ? "true" : "false"
    case .strings(let x): x.joined(separator: "、")
    }
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if let b = try? c.decode(Bool.self) {
      self = .boolean(b)
    } else if let n = try? c.decode(Int.self) {
      self = .integer(n)
    } else if let s = try? c.decode(String.self) {
      self = .string(s)
    } else if let list = try? c.decode([String].self) {
      self = .strings(list)
    } else {
      throw WorkspaceError.message("字段仅支持字符串、整数、布尔值和字符串数组。")
    }
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .string(let x): try c.encode(x)
    case .integer(let x): try c.encode(x)
    case .boolean(let x): try c.encode(x)
    case .strings(let x): try c.encode(x)
    }
  }
}
typealias EngineData = [String: FieldValue]
typealias EngineSchema = [String: FieldType]
enum EngineJSON {
  static func encode<T: Encodable>(_ value: T, pretty: Bool = false) throws -> Data {
    let e = JSONEncoder()
    e.outputFormatting =
      pretty
      ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      : [.sortedKeys, .withoutEscapingSlashes]
    return try e.encode(value)
  }
  static func show<T: Encodable>(_ value: T, pretty: Bool = true) -> String {
    String(decoding: (try? encode(value, pretty: pretty)) ?? Data(), as: UTF8.self)
  }
  static func digest<T: Encodable>(_ value: T) -> String {
    SHA256.hash(data: (try? encode(value)) ?? Data()).map { String(format: "%02x", $0) }.joined()
  }
  static func check(_ data: EngineData, _ fields: EngineSchema) throws {
    guard data.mapValues(\.type) == fields else {
      throw WorkspaceError.message("实际字段或类型与声明不符。需要 " + show(fields, pretty: false))
    }
    guard try encode(data).count <= 32768 else {
      throw WorkspaceError.message("单次结构化数据上限为 32 KiB。")
    }
  }
  static func validKey(_ key: String) -> Bool {
    key.range(of: #"^[a-zA-Z][a-zA-Z0-9_]{0,39}$"#, options: .regularExpression) != nil
  }
}

enum ExtensionKind: String, Codable, Sendable, CaseIterable {
  case rule, script, app
  var name: String {
    switch self {
    case .rule: "业务规则"
    case .script: "脚本工具"
    case .app: "应用连接器"
    }
  }
  var icon: String {
    switch self {
    case .rule: "arrow.triangle.branch"
    case .script: "terminal"
    case .app: "macwindow"
    }
  }
}
struct BusinessRule: Codable, Equatable, Sendable {
  enum Op: String, Codable, Sendable { case eq, gt, contains }
  let field: String
  let op: Op
  let value: FieldValue
  var yes: EngineData
  var no: EngineData
  func evaluate(_ data: EngineData) throws -> EngineData {
    guard let actual = data[field], actual.type == value.type else {
      throw WorkspaceError.message("缺少条件字段或类型不匹配。")
    }
    let matched: Bool
    switch (op, actual, value) {
    case (.eq, _, _): matched = actual == value
    case (.gt, .integer(let x), .integer(let y)): matched = x > y
    case (.contains, .string(let x), .string(let y)): matched = x.contains(y)
    default: throw WorkspaceError.message("gt 需要整数，contains 需要字符串。")
    }
    return matched ? yes : no
  }
}
struct EnginePlugin: Codable, Equatable, Identifiable, Sendable {
  var version = 1
  var id: String
  var name: String
  var summary: String
  var kind: ExtensionKind
  var inputs: EngineSchema
  var outputs: EngineSchema
  var rule: BusinessRule?
  var script: String?
  var bundleID: String?
  var fingerprint: String { EngineJSON.digest(self) }
  func validate() throws {
    guard version == 1,
      id.range(of: #"^[a-z][a-z0-9_.-]{2,59}$"#, options: .regularExpression) != nil,
      !["finish", "ask"].contains(id), !id.hasPrefix("core."), !id.hasPrefix("link.")
    else {
      throw WorkspaceError.message(
        "版本需为 1，插件 ID 使用小写字母开头的 3–60 位英文标识，不可占用 core.、link.、ask 或 finish。")
    }
    guard !name.leTrim.isEmpty, name.count <= 48, !summary.leTrim.isEmpty, summary.count <= 240,
      inputs.count <= 16, (1...16).contains(outputs.count),
      (Array(inputs.keys) + Array(outputs.keys)).allSatisfy(EngineJSON.validKey),
      try EngineJSON.encode(self).count <= 65536
    else { throw WorkspaceError.message("请核对名称、用途和字段。最多 16 个输入、16 个输出，插件最大 64 KiB。") }
    switch kind {
    case .rule:
      guard let rule, script == nil, bundleID == nil, inputs[rule.field] == rule.value.type else {
        throw WorkspaceError.message("规则字段必须在输入中声明。")
      }
      _ = try rule.evaluate([rule.field: rule.value])
      try EngineJSON.check(rule.yes, outputs)
      try EngineJSON.check(rule.no, outputs)
    case .script:
      guard let script, !script.leTrim.isEmpty, script.utf8.count <= 16384, !script.contains("\0"),
        bundleID == nil, rule == nil
      else { throw WorkspaceError.message("请填写不超过 16 KiB 的 zsh 脚本。") }
    case .app:
      guard let bundleID,
        bundleID.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression)
          != nil,
        script == nil, rule == nil, outputs == ["bundle": .string, "pid": .integer]
      else { throw WorkspaceError.message("需要应用 Bundle ID，并声明 bundle 字符串和 pid 整数输出。") }
    }
  }
  static func parse(_ raw: String) throws -> Self {
    guard raw.utf8.count <= 65536,
      let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
      Set(object.keys).isSubset(of: [
        "version", "id", "name", "summary", "kind", "inputs", "outputs", "rule", "script",
        "bundleID",
      ])
    else { throw WorkspaceError.message("插件 JSON 过大或包含未知字段。") }
    let plugin = try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    try plugin.validate()
    return plugin
  }
  static let examples: [Self] = [
    .init(
      id: "demo.release", name: "发布风险判断", summary: "根据 Git 变更数量生成风险标记与复核标题。", kind: .rule,
      inputs: ["changed": .integer], outputs: ["needsReview": .boolean, "title": .string],
      rule: .init(
        field: "changed", op: .gt, value: .integer(0),
        yes: ["needsReview": .boolean(true), "title": .string("复核本地变更后再发布")],
        no: ["needsReview": .boolean(false), "title": .string("工作树干净，可进入下一轮验收")])),
    .init(
      id: "demo.format", name: "整理交付摘要", summary: "把标题整理为一段可复用的交付文字。", kind: .script,
      inputs: ["title": .string], outputs: ["text": .string],
      script:
        "set -eu\nvalue=$(/usr/bin/plutil -extract title raw -o - \"$1\")\nprintf '{\"text\":\"\"}' | /usr/bin/plutil -replace text -string \"交付记录 · $value\" -o - -"
    ),
    .init(
      id: "demo.textedit", name: "交给文本编辑", summary: "将 text 字段作为 JSON 文件交给 macOS 文本编辑。", kind: .app,
      inputs: ["text": .string], outputs: ["bundle": .string, "pid": .integer],
      bundleID: "com.apple.TextEdit"),
  ]
}
struct InstalledTool: Codable, Identifiable, Sendable {
  var id: String { plugin.id }
  var plugin: EnginePlugin
  var enabled = false
  var revision = UUID()
}
@MainActor
final class PluginLibrary: ObservableObject {
  let url: URL
  @Published private(set) var tools: [InstalledTool] = []
  @Published private(set) var error = ""
  private var protected = false
  var changed: (() -> Void)?
  init(directory: URL) {
    url = directory.appendingPathComponent("xiaole-plugins.json")
    guard VaultRecord(url).exists() else { return }
    do {
      let values = try JSONDecoder().decode([InstalledTool].self, from: VaultRecord(url).read())
      guard Set(values.map(\.id)).count == values.count else {
        throw WorkspaceError.message("ID 冲突")
      }
      for v in values { try v.plugin.validate() }
      tools = values
    } catch {
      protected = true
      self.error = "插件库无法读取，已保护原文件，插件不可用。"
    }
  }
  func set(_ tools: [InstalledTool]) throws {
    guard !protected, tools.count <= 64 else { throw WorkspaceError.message("插件库只读或已达到 64 个插件。") }
    try VaultRecord(url).write(JSONEncoder().encode(tools))
    self.tools = tools
    changed?()
  }
  func install(_ plugin: EnginePlugin, replacing: Bool = false) throws {
    try plugin.validate()
    if !replacing && tools.contains(where: { $0.id == plugin.id }) {
      throw WorkspaceError.message("已有同名 ID，请确认更新。")
    }
    try set([InstalledTool(plugin: plugin)] + tools.filter { $0.id != plugin.id })
  }
  func enable(_ id: String, _ flag: Bool) throws {
    guard let i = tools.firstIndex(where: { $0.id == id }) else { return }
    var values = tools
    values[i].enabled = flag
    values[i].revision = UUID()
    try set(values)
  }
  func remove(_ id: String) throws { try set(tools.filter { $0.id != id }) }
  func resolve(_ grant: EngineGrant) throws -> EnginePlugin {
    guard let current = tools.first(where: { $0.id == grant.id }), current.enabled,
      current.revision == grant.revision, current.plugin.fingerprint == grant.digest
    else { throw WorkspaceError.message("插件已停用、移除或更新，请重新授权。") }
    return current.plugin
  }
}
