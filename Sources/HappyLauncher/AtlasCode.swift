import Foundation

struct AtlasSymbol: Codable, Equatable, Sendable {
  var name: String
  var line: Int
  var signature: String
}
struct AtlasCode: Codable, Sendable {
  var language: String
  var symbols = [AtlasSymbol]()
  var imports = [String]()
  var calls = [String]()
  static let languages = ["swift": "Swift", "lua": "Lua", "cs": "C#", "rs": "Rust"]
  private static let patterns = [
    "swift":
      #"\b(?:class|struct|enum|protocol|actor|func|extension|typealias)\s+([A-Za-z_\p{L}][\w]*)"#,
    "rs": #"\b(?:fn|struct|enum|trait|impl|type|mod)\s+([A-Za-z_]\w*)"#,
    "cs":
      #"\b(?:class|interface|enum|record|struct|namespace)\s+([\w.]+)|^\s*(?:(?:public|private|internal|protected|static|async|virtual|override|sealed|partial|unsafe|extern|abstract|new)\s+)+(?:[\w.<>\[\],?]+\s+)?(\w+)\s*(?:<[^>]+>)?\s*\("#,
    "lua": #"(?:^|\s)function\s+([\w.:]+)|([\w.:]+)\s*=\s*function\s*\("#,
  ].mapValues { try! NSRegularExpression(pattern: $0) }
  private static let module = try! NSRegularExpression(
    pattern:
      #"(?:^\s*(?:@testable\s+|pub\s+)?(?:import|using|use)\s+([\w.:]+)|\brequire\s*\(?\s*["']([\w./]+)["'])"#
  )
  private static let invocation = try! NSRegularExpression(pattern: #"\b([a-zA-Z_]\w*)\s*\("#)
  private static let strings = try! NSRegularExpression(
    pattern: #""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#)
  static func read(_ text: String, ext: String) -> Self? {
    guard let language = languages[ext], let decl = patterns[ext] else { return nil }
    var result = Self(language: language)
    var calls = Set<String>()
    var imports = Set<String>()
    var block = false
    func value(_ match: NSTextCheckingResult, _ line: String) -> String? {
      for i in 1..<match.numberOfRanges {
        if let r = Range(match.range(at: i), in: line) { return String(line[r].prefix(100)) }
      }
      return nil
    }
    for (i, raw) in text.components(separatedBy: "\n").prefix(6000).enumerated() {
      let line = String(raw.prefix(800)).trimmingCharacters(in: .whitespacesAndNewlines)
      let lua = ext == "lua"
      let end = lua ? "]]" : "*/"
      if block {
        if line.contains(end) { block = false }
        continue
      }
      if line.hasPrefix(lua ? "--[[" : "/*") {
        block = !line.contains(end)
        continue
      }
      if line.isEmpty || line.hasPrefix(lua ? "--" : "//") { continue }
      if let m = module.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
        let ref = value(m, line), imports.count < 64
      {
        imports.insert(ref)
      }
      let stripped = strings.stringByReplacingMatches(
        in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "…")
      let clean = stripped.components(separatedBy: lua ? "--" : "//")[0]
      let range = NSRange(clean.startIndex..., in: clean)
      var declared = ""
      if let m = decl.firstMatch(in: clean, range: range), let name = value(m, clean),
        result.symbols.count < 150
      {
        declared = String(name.split(whereSeparator: { $0 == "." || $0 == ":" }).last ?? "")
        let signature = String(clean.prefix(180).prefix(while: { $0 != "{" })).components(
          separatedBy: "=>")[0]
        result.symbols.append(.init(name: name, line: i + 1, signature: signature))
      }
      if calls.count < 240 {
        for m in invocation.matches(in: clean, range: range) {
          if let name = value(m, clean), name != declared,
            !["if", "switch", "for", "return", "while", "catch", "require", "function", "guard"]
              .contains(name)
          {
            calls.insert(name)
          }
        }
      }
    }
    result.imports = imports.sorted()
    result.calls = Array(calls.sorted().prefix(240))
    return result
  }
  var outline: String {
    var lines = [language + " · \(symbols.count) 个定义"]
    if !imports.isEmpty { lines.append("模块 · " + imports.joined(separator: "、")) }
    lines += symbols.map { "L\($0.line)  " + $0.signature }
    if !calls.isEmpty { lines.append("调用线索 · " + calls.joined(separator: "、")) }
    return lines.joined(separator: "\n")
  }
}
struct AtlasDelta: Codable, Sendable, Equatable {
  var added = 0, changed = 0, removed = 0, reused = 0
  var summary: String { "新增 \(added) · 更新 \(changed) · 移除 \(removed) · 复用 \(reused)" }
  var modified: Bool { added + changed + removed > 0 }
}
struct AtlasFile: Identifiable {
  var path: String
  var code: AtlasCode
  var id: String { path }
  func linked(_ files: [AtlasFile]) -> [AtlasFile] {
    let names = Set(code.calls)
    return files.filter { f in
      f.path != path
        && f.code.symbols.contains { s in
          names.contains(
            String(s.name.split(whereSeparator: { $0 == "." || $0 == ":" }).last ?? ""))
        }
    }
  }
}
extension KnowledgeScan {
  var files: [AtlasFile] {
    pages.compactMap { p in p.code.map { AtlasFile(path: p.path, code: $0) } }
  }
}
