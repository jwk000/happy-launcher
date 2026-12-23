import CryptoKit
import Foundation
import NaturalLanguage

struct AtlasPassage: Identifiable, Sendable {
  let hit: KnowledgeHit
  let quote: String
  let line: Int
  let similarity: Double
  let score: Double
  var id: String { hit.id + "#" + String(line) }
  var location: String {
    switch hit.kind {
    case .file: hit.key + " · 第 \(line) 行起"
    case .code: hit.key + " · 代码索引"
    default: hit.kind.rawValue + " · " + hit.title
    }
  }
}
struct AtlasResult: Sendable {
  var passages = [AtlasPassage]()
  var dimensions = 0
  var reused = 0
  var computed = 0
  var truncated = false
  var label: String {
    (dimensions == 0 ? "本机词项检索" : "本机语义 · \(dimensions) 维 · 复用 \(reused) 段")
      + (truncated ? " · 部分索引" : "")
  }
}
actor AtlasVectors {
  private var cache = [String: [Float]]()
  private var chinese = NLEmbedding.sentenceEmbedding(for: .simplifiedChinese)
  private var english = NLEmbedding.sentenceEmbedding(for: .english)
  private var centroids = [Int: [Double]]()
  // Remove the common direction of short texts before comparing cosine scores.
  private func encode(_ text: String, _ model: NLEmbedding) -> [Float]? {
    let size = model.dimension
    if centroids[size] == nil {
      let anchors =
        size == 640
        ? [
          "一个人正在工作", "今天天气很好", "这是一个问题", "如何解决？", "项目记录和说明", "计划与进展", "昨天的结果", "用于测试的示例", "文件和目录",
          "版本已更新", "这是一个普通的句子", "工作内容是什么",
        ]
        : [
          "A new project", "Today is a great day", "How can I do this?", "Please check this file",
          "Tasks and progress", "Project documentation", "Why does this happen?",
          "This is a sample", "A short sentence", "Here are the results",
        ]
      let samples = anchors.compactMap { model.vector(for: $0) }
      var sum = Array(repeating: 0.0, count: size)
      for sample in samples { for i in sum.indices { sum[i] += sample[i] / Double(samples.count) } }
      centroids[size] = sum
    }
    guard var v = model.vector(for: text), let center = centroids[size] else { return nil }
    for i in v.indices { v[i] -= center[i] }
    return Self.normalized(v)
  }
  private static let concepts = [
    ["启动", "打开应用", "首屏", "加载", "等待", "冷启", "launch", "startup", "loading"],
    ["慢", "耗时", "性能", "卡顿", "提速", "延迟", "优化", "latency", "performance"],
    ["崩溃", "退出", "闪退", "异常终止", "crash", "panic"],
    ["发版", "上线", "打包", "交付", "发布", "release", "deploy"],
    ["校验", "核实", "检查", "核对", "验收", "验证", "verify", "check"],
    ["不一致", "对不上", "不同步", "不匹配", "错位", "mismatch"],
    ["失败", "报错", "错误", "异常", "故障", "error", "exception"],
    ["撤回", "恢复", "回退", "还原", "回滚", "rollback"],
    ["改动", "修改", "变更", "diff", "change"],
    ["待办", "未完成", "跟进", "任务", "todo"],
    ["登录", "登入", "鉴权", "登陆", "登录态", "login", "signin"],
    ["图片", "贴图", "素材", "资源", "图标", "asset", "texture"],
  ]
  private static func conceptsFor(_ text: String) -> Set<Int> {
    let value = text.lowercased()
    return Set(concepts.indices.filter { i in concepts[i].contains(where: { value.contains($0) }) })
  }
  private static func normalized(_ raw: [Double]) -> [Float] {
    let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
    return raw.map { Float($0 / max(norm, 0.000001)) }
  }
  private static func dot(_ x: [Float], _ y: [Float]) -> Double {
    guard x.count == y.count, !x.isEmpty else { return 0 }
    var sum: Float = 0
    for i in x.indices { sum += x[i] * y[i] }
    return Double(sum)
  }
  private static func parts(_ text: String) -> [(Int, String)] {
    var result = [(Int, String)]()
    var buffer = ""
    var start = 1
    func flush() {
      if !buffer.isEmpty {
        result.append((start, buffer))
        buffer = ""
      }
    }
    for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      if result.count >= 90 { break }
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty {
        if buffer.count > 70 { flush() }
        continue
      }
      if buffer.count + line.count > 265 || (line.hasPrefix("#") && buffer.count > 105) { flush() }
      var slice = line[...]
      while slice.count > 265, result.count < 90 {
        result.append((i + 1, String(slice.prefix(265))))
        slice = slice.dropFirst(240)
      }
      if result.count >= 90 { break }
      if buffer.isEmpty { start = i + 1 } else { buffer += "\n" }
      buffer += slice
    }
    flush()
    return result
  }
  func retrieve(_ records: [KnowledgeHit], query: String, limit: Int = 6) throws -> AtlasResult {
    try Task.checkCancellation()
    let input = String(query.leTrim.prefix(600))
    guard !input.isEmpty else { return .init() }
    let isChinese = input.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
    let model = isChinese ? chinese : english
    let queryVec = model.flatMap { encode(input, $0) } ?? []
    var output = AtlasResult(dimensions: queryVec.count)
    let terms = KnowledgeQuery(input)
    let tags = Self.conceptsFor(input)
    let ranked = terms.rank(records)
    let lex = Dictionary(ranked.map { ($0.id, $0.score) }, uniquingKeysWith: max)
    let candidates = ranked + records.filter { lex[$0.id] == nil }
    var best = [AtlasPassage]()
    let chunks = candidates.prefix(500).map {
      ($0, Self.parts($0.text.isEmpty ? $0.title : $0.text))
    }
    if candidates.count > 500 { output.truncated = true }
    var remaining = 1800
    for (n, pair) in chunks.enumerated() {
      let (hit, parts) = pair
      let quota = max(1, remaining / max(1, chunks.count - n))
      let head = hit.title + " " + hit.detail
      let titleTags = Self.conceptsFor(hit.title)
      let ordered: [(Int, String)]
      if parts.count > quota {
        output.truncated = true
        ordered = Array(
          parts.sorted { a, b in
            terms.terms.reduce(0) { $0 + (a.1.leHas($1) ? 1 : 0) }
              > terms.terms.reduce(0) { $0 + (b.1.leHas($1) ? 1 : 0) }
          }.prefix(quota))
      } else {
        ordered = parts
      }
      remaining -= ordered.count
      var top: AtlasPassage?
      for (line, part) in ordered {
        try Task.checkCancellation()
        let value = hit.title + "\n" + part
        let digest =
          String(queryVec.count) + ":"
          + Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
        var similarity = 0.0
        if !queryVec.isEmpty, let model {
          if let v = cache[digest] {
            similarity = Self.dot(v, queryVec)
            output.reused += 1
          } else if let v = encode(value, model) {
            if cache.count >= 5000 { cache.removeAll(keepingCapacity: true) }
            cache[digest] = v
            output.computed += 1
            similarity = Self.dot(v, queryVec)
          }
        }
        let matches = terms.terms.filter { part.leHas($0) }.count
        let matchedTags = tags.intersection(Self.conceptsFor(part).union(titleTags)).count
        let lexical = Double(min(70, lex[hit.id] ?? 0)) * 0.32 + Double(min(matches, 4) * 9)
        var score = lexical + Double(matchedTags) * 12 + max(0, similarity) * 24
        if terms.history && part.leHas("修复", "原因", "处理", "解决", "方案", "先", "恢复") { score += 5 }
        if hit.kind == .code && terms.terms.contains(where: { head.leHas($0) || part.leHas($0) }) {
          score += 5
        }
        if hit.kind == .guide && input.leHas("规范", "要求", "约定", "规则") { score += 14 }
        if hit.kind == .file && part.leHas("解决办法", "处理方法", "验收依据") { score += 5 }
        if part.hasPrefix("#") && part.count < 24 { score -= 6 }
        if part.leHas("解决办法", "处理方法", "建议", "修复", "先", "按需") { score += 4 }
        guard lexical > 0 || matchedTags > 0 || similarity >= 0.87 else { continue }
        let item = AtlasPassage(
          hit: hit, quote: part, line: line, similarity: similarity, score: score)
        if score > (top?.score ?? -1) { top = item }
      }
      if let top { best.append(top) }
    }
    try Task.checkCancellation()
    output.passages = Array(best.sorted { $0.score > $1.score }.prefix(limit))
    return output
  }
}
