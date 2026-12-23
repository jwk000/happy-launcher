import AppKit

// Only these portable types cross the sharing boundary. No grants or runtime targets.
struct SkillTransform: Codable, Equatable, Sendable {
  var op: HandoffOp
  var rule: TextOperation = .unique
  var edge = 1280
  var step: HandoffStep { .init(op: op, rule: rule, edge: edge) }
}
struct SkillPrep: Codable, Equatable, Sendable {
  var actions: [SkillTransform]
  var destination: HandoffDestination
  init?(_ flow: HandoffFlow) {
    guard let safe = LeHabit.sanitized(flow) else { return nil }
    actions = safe.steps.map { .init(op: $0.op, rule: $0.rule, edge: $0.edge) }
    destination = safe.destination
  }
  var flow: HandoffFlow {
    .init(name: "材料处理", steps: actions.map(\.step), destination: destination)
  }
  var textResult: Bool {
    guard let last = actions.last(where: { $0.op != .keep }) else { return false }
    return ![.diff, .resize].contains(last.op)
  }
  var tool: EngineTool {
    .init(
      "core.material", "处理接力盘材料", flow.summary, [:],
      textResult ? ["text": .string, "items": .integer] : ["items": .integer], true)
  }
  func validate() throws {
    guard !actions.isEmpty, actions.count <= 16,
      ![.device, .command, .batch].contains(destination),
      actions.allSatisfy({ !$0.rule.replaces && (1...32000).contains($0.edge) })
    else { throw WorkspaceError.message("不支持这组材料步骤或去向。") }
  }
  func snapshot(_ items: [HandoffItem]) throws -> String {
    try flow.validate(items)
    return EngineJSON.digest(try items.map { [$0.id.uuidString, try LeSnapshot.signature($0)] })
  }
  @MainActor func execute(_ model: LauncherModel, job: GoalJob, token: ProcessCancellation)
    async throws -> EngineOutput
  {
    let tray = model.handoff
    let values = tray.selection
    guard !tray.busy, try snapshot(values) == job.engine?.materialFingerprint else {
      throw WorkspaceError.message("接力盘选择或文件已变化，请重新运行技能。")
    }
    let operations = actions
    let task = Task.detached(priority: .userInitiated) {
      var output = values
      for action in operations {
        try Task.checkCancellation()
        guard !token.isCancelled else { throw CancellationError() }
        output = try action.step.apply(output)
      }
      return output
    }
    let result = try await withTaskCancellationHandler(
      operation: { try await task.value }, onCancel: { task.cancel() })
    try Task.checkCancellation()
    guard !token.isCancelled, !tray.busy, model.goals.space == job.workspace,
      try snapshot(tray.selection) == job.engine?.materialFingerprint
    else { throw WorkspaceError.message("工作空间或材料已变化，未交付结果。") }
    var fields: EngineData = ["items": .integer(result.count)]
    if textResult {
      let text = result.compactMap {
        if case .text(let value) = $0.content { return value }
        return nil
      }.joined(separator: "\n")
      fields["text"] = .string(text)
    }
    try EngineJSON.check(fields, tool.outputs)
    try tray.deliver(result, to: destination)
    return .init(values: fields, note: "已处理 \(result.count) 项 · " + destination.rawValue)
  }
}

struct SkillNode: Codable, Equatable, Identifiable, Sendable {
  var id: String
  var digest: String?
  var condition: String?
  var upstream: Bool?
  // References use stable tool IDs. Step indices can change when two skills are composed.
  var sources: [String: String]?
  init(_ id: String, condition: String? = nil) {
    self.id = id
    self.condition = condition
  }
  init(_ g: EngineGrant) {
    self.id = g.id
    digest = g.digest
    condition = g.condition
    upstream = g.link?.inputFrom != nil ? true : nil
  }
}

struct SkillRecipe: Codable, Equatable, Sendable {
  var prep: SkillPrep?
  var minutes: Int?
  var nodes = [SkillNode]()
  static let recap = EngineTool(
    "core.recap", "回顾今天的工作", "读取今日完成、专注与未完成事项，生成回顾正文。", [:], ["text": .string])
  var focus: EngineTool {
    .init(
      "core.focus", "开始专注", "开始 \(minutes ?? 25) 分钟的专注计时，不覆盖正在运行的计时。", [:], ["minutes": .integer],
      true)
  }
  var key: String { EngineJSON.digest(self) }
  var count: Int { nodes.count + (prep == nil ? 0 : 1) }
  var extras: [EngineTool] { [Self.recap, focus] + (prep.map { [$0.tool] } ?? []) }
  func validate() throws {
    try prep?.validate()
    guard (1...12).contains(count), Set(nodes.map(\.id)).count == nodes.count,
      (1...180).contains(minutes ?? 25),
      minutes == nil || nodes.contains(where: { $0.id == "core.focus" })
    else { throw WorkspaceError.message("技能需要 1–12 个不同工具，专注时长为 1–180 分钟。") }
    var known: Set<String> = prep == nil ? [] : ["core.material"]
    for node in nodes {
      guard
        node.id.range(of: #"^[a-zA-Z][a-zA-Z0-9_.-]{2,59}\z"#, options: .regularExpression) != nil,
        node.id != "core.material", node.id != "ask", node.id != "finish",
        (node.sources ?? [:]).count <= 16
      else { throw WorkspaceError.message("无效工具标识或字段数量。") }
      if node.id.hasPrefix("core.") || node.id.hasPrefix("link.") {
        guard node.digest == nil else { throw WorkspaceError.message("内置工具不能声明插件指纹。") }
      } else {
        guard let hash = node.digest,
          hash.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil
        else { throw WorkspaceError.message("缺少插件指纹。") }
      }
      if let c = node.condition, !EngineJSON.validKey(c.hasPrefix("!") ? String(c.dropFirst()) : c)
      {
        throw WorkspaceError.message("条件应为布尔字段或 !字段名。")
      }
      for (input, source) in node.sources ?? [:] {
        guard EngineJSON.validKey(input), let dot = source.lastIndex(of: "."),
          EngineJSON.validKey(String(source[source.index(after: dot)...])),
          known.contains(String(source[..<dot])) || source[..<dot] == "input"
        else { throw WorkspaceError.message("字段来源必须是初始输入或前面的工具。") }
      }
      known.insert(node.id)
    }
  }
  mutating func append(_ other: Self) throws {
    var next = self
    if let stage = other.prep {
      if let previous = prep, previous.destination == .tray, nodes.isEmpty {
        next.prep = stage
        next.prep?.actions = previous.actions + stage.actions
      } else if count == 0 {
        next.prep = stage
      } else {
        throw WorkspaceError.message("材料处理必须位于开头。串联两段材料处理时，前段须放回接力盘。")
      }
    }
    for node in other.nodes {
      if let existing = next.nodes.first(where: { $0.id == node.id }) {
        guard existing == node, node.id != "core.focus" || minutes == other.minutes else {
          throw WorkspaceError.message("重复工具的设置不同，请先编辑。")
        }
        continue
      }
      next.nodes.append(node)
    }
    if let duration = other.minutes { next.minutes = duration }
    try next.validate()
    self = next
  }
  func grants(_ catalog: [EngineGrant]) throws -> [EngineGrant] {
    try validate()
    var result = prep.map { [EngineGrant($0.tool)] } ?? []
    for node in nodes {
      guard var g = (catalog + extras.map(EngineGrant.init)).first(where: { $0.id == node.id }),
        g.digest == node.digest
      else {
        throw WorkspaceError.message("缺少工具、插件未启用或版本不符 · " + node.id)
      }
      if node.upstream == true {
        g.useResult(true)
        guard let source = g.link?.inputFrom,
          result.contains(where: { $0.id == EngineGrant(source).id })
        else { throw WorkspaceError.message("请先添加对应的 Finder 选中项或浏览器读取工具。") }
      }
      g.condition = node.condition
      result.append(g)
    }
    return result
  }
  func inputs(_ grants: [EngineGrant]) throws -> EngineSchema {
    var fields = EngineSchema()
    var external = EngineSchema()
    func require(_ key: String, _ type: FieldType) throws {
      guard external[key] == nil || external[key] == type else {
        throw WorkspaceError.message("输入类型冲突 · " + key)
      }
      external[key] = type
      fields["input." + key] = type
    }
    for g in grants {
      if let c = g.condition {
        let name = c.hasPrefix("!") ? String(c.dropFirst()) : c
        if !fields.contains(where: { $0.key.hasSuffix("." + name) && $0.value == .boolean }) {
          try require(name, .boolean)
        }
      }
      let mapping = nodes.first(where: { $0.id == g.id })?.sources ?? [:]
      guard mapping.keys.allSatisfy({ g.tool.inputs[$0] != nil }) else {
        throw WorkspaceError.message("存在未声明的字段绑定。")
      }
      for (key, type) in g.tool.inputs {
        if let source = mapping[key] {
          if let origin = g.link?.inputFrom, source != EngineGrant(origin).id + "." + key {
            throw WorkspaceError.message("应用目标的来源不正确。")
          }
          if source.hasPrefix("input.") {
            try require(String(source.dropFirst(6)), type)
          } else if fields[source] != type {
            throw WorkspaceError.message("找不到同类型来源 · " + source)
          }
        } else if !fields.contains(where: { $0.key.hasSuffix("." + key) && $0.value == type }) {
          try require(key, type)
        }
      }
      for (key, type) in g.tool.outputs { fields[g.id + "." + key] = type }
    }
    guard external.count <= 24 else { throw WorkspaceError.message("最多允许 24 个初始字段。") }
    return external
  }
  func source(_ grant: EngineGrant, key: String, run: EngineRun) -> String? {
    guard let value = nodes.first(where: { $0.id == grant.id })?.sources?[key] else {
      return grant.link?.inputFrom != nil
        ? run.upstream(grant) : run.latest(key, as: grant.tool.inputs[key]!)
    }
    if value.hasPrefix("input.") { return value }
    guard let dot = value.lastIndex(of: "."),
      let i = run.status.firstIndex(where: { $0.choice.tool == value[..<dot] })
    else { return nil }
    return "s\(i+1)" + String(value[dot...])
  }
  static func learned(_ job: GoalJob) -> Self? {
    guard job.state == .finished, job.cursor == job.steps.count else { return nil }
    guard let run = job.engine else {
      guard job.steps.allSatisfy({ $0.op == .connector || $0.op == .review }) else { return nil }
      var r = Self()
      for step in job.steps where step.op == .connector {
        guard let req = step.link, let verdict = step.receipt?.verdict,
          [.verified, .attention].contains(verdict)
        else { return nil }
        var node = SkillNode(EngineGrant(req.action))
        if req.inputFrom != nil { node.upstream = true }
        r.nodes.append(node)
      }
      return (try? r.validate()) == nil ? nil : r
    }
    guard !run.revoked, run.final != nil, !run.status.isEmpty,
      job.steps.allSatisfy({ $0.op == .intelligent }),
      run.status.allSatisfy({ [.verified, .attention].contains($0.status) })
    else { return nil }
    if let skill = run.skill { return skill }
    var r = Self()
    for (i, entry) in run.status.enumerated() {
      guard let g = run.grants.first(where: { $0.id == entry.choice.tool }) else { return nil }
      var node = SkillNode(g)
      var sources = [String: String]()
      for b in entry.choice.bindings {
        let parts = b.source.split(separator: ".")
        guard parts.count == 2 else { return nil }
        if parts[0] == "input" {
          sources[b.input] = b.source
        } else if let n = Int(parts[0].dropFirst()), n > 0, n <= i {
          sources[b.input] = run.status[n - 1].choice.tool + "." + parts[1]
        } else {
          return nil
        }
      }
      if !sources.isEmpty { node.sources = sources }
      r.nodes.append(node)
    }
    return (try? r.validate()) == nil ? nil : r
  }
}
