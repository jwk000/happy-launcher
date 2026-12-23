import AppKit
import Combine

struct SkillCard: Codable, Equatable, Sendable {
  var version = 1
  var name: String
  var keywords = ""
  var recipe: SkillRecipe
  func validate() throws {
    guard version == 1, !name.leTrim.isEmpty, name.count <= 48, keywords.count <= 120,
      !(name + keywords).contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 } == true })
    else { throw WorkspaceError.message("技能需要 1–48 字名称，关键词最多 120 字，版本须为 1。") }
    try recipe.validate()
    guard try EngineJSON.encode(self, pretty: true).count <= 65536 else {
      throw WorkspaceError.message("技能文件不能超过 64 KiB。")
    }
  }
  static func parse(_ data: Data) throws -> Self {
    guard data.count <= 65536, let value = try? JSONDecoder().decode(Self.self, from: data),
      let obj = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
      let decoded = try JSONSerialization.jsonObject(with: EngineJSON.encode(value))
        as? NSDictionary,
      obj.isEqual(decoded)
    else { throw WorkspaceError.message("技能清单包含未知字段、格式错误或超过 64 KiB。") }
    try value.validate()
    return value
  }
  static var templates: [Self] {
    var risk = SkillNode("demo.release")
    risk.digest = EnginePlugin.examples[0].fingerprint
    var summary = SkillNode("demo.format")
    summary.digest = EnginePlugin.examples[1].fingerprint
    return [
      .init(
        name: "晨间简报", keywords: "早上 开工 今日待办 简报",
        recipe: .init(nodes: [
          .init("core.today"), .init("core.brief"), .init("core.handoff", condition: "hasTasks"),
        ])),
      .init(
        name: "交付前核对", keywords: "Git 发布 交付",
        recipe: .init(nodes: [.init(EngineGrant(.git)), risk, summary, .init("core.note")])),
      .init(
        name: "清理重复行", keywords: "清单 文本 去重", recipe: .init(prep: SkillPrep(HandoffFlow.samples[1]))),
      .init(
        name: "下班回顾", keywords: "下班 日报 总结",
        recipe: .init(nodes: [.init("core.recap"), .init("core.note")])),
      .init(
        name: "进入专注", keywords: "专注 计时", recipe: .init(minutes: 25, nodes: [.init("core.focus")])),
      .init(
        name: "看图摘录", keywords: "图片 截图 OCR 识字",
        recipe: .init(prep: SkillPrep(HandoffFlow.samples[0]))),
    ]
  }
}
struct SavedSkill: Codable, Identifiable, Sendable {
  var id = UUID()
  var card: SkillCard
  var pinned = false
}
struct SkillPattern: Codable, Sendable {
  var recipe: SkillRecipe
  var samples = [Date]()
}
struct SkillPick: Identifiable {
  var card: SkillCard
  var reason: String
  var saved: UUID?
  var score = 0
  var id: String { saved?.uuidString ?? card.recipe.key }
  var hintID: String { "skill/" + id }
}
private struct SkillBook: Codable {
  var version = 1
  var spaces = [String: [SavedSkill]]()
}
@MainActor
final class SkillLibrary: ObservableObject {
  unowned let model: LauncherModel
  @Published private var book = SkillBook()
  @Published private(set) var error = ""
  var space: String { model.store.activeWorkspace.id }
  var items: [SavedSkill] {
    let values = book.spaces[space] ?? []
    return values.filter(\.pinned) + values.filter { !$0.pinned }
  }
  var url: URL { model.dataDirectory.appendingPathComponent("xiaole-skills.json") }
  init(_ model: LauncherModel) {
    self.model = model
    guard VaultRecord(url).exists() else { return }
    do {
      let loaded = try JSONDecoder().decode(SkillBook.self, from: VaultRecord(url).read())
      guard loaded.version == 1 else { throw WorkspaceError.message("不支持此版本") }
      for values in loaded.spaces.values {
        guard Set(values.map(\.id)).count == values.count, values.count <= 128 else {
          throw WorkspaceError.message("技能索引损坏")
        }
        for item in values { try item.card.validate() }
      }
      book = loaded
    } catch { self.error = "技能库无法读取，原文件已保护。" }
  }
  func persist(_ items: [SavedSkill]) throws {
    guard error.isEmpty, !model.store.isReadOnly, items.count <= 128 else {
      throw WorkspaceError.message("技能库只读或超过 128 个技能。")
    }
    var next = book
    next.spaces[space] = items
    try VaultRecord(url).write(EngineJSON.encode(next))
    book = next
  }
  @discardableResult func save(_ card: SkillCard, editing: UUID? = nil) throws -> SavedSkill {
    try card.validate()
    let grants = try card.recipe.grants(model.engine.catalog)
    _ = try card.recipe.inputs(grants)
    var next = items
    guard
      !next.contains(where: {
        $0.id != editing && $0.card.name.leTrim.lowercased() == card.name.leTrim.lowercased()
      })
    else { throw WorkspaceError.message("本工作空间已有同名技能，请换一个名称。") }
    var saved = SavedSkill(card: card)
    saved.card.name = card.name.leTrim
    if let editing {
      guard let old = next.first(where: { $0.id == editing }) else {
        throw WorkspaceError.message("原技能已移除。")
      }
      saved.id = editing
      saved.pinned = old.pinned
      next.removeAll { $0.id == editing }
    }
    try persist([saved] + next)
    return saved
  }
  func remove(_ id: UUID) throws { try persist(items.filter { $0.id != id }) }
  func pin(_ id: UUID) throws {
    var list = items
    guard let i = list.firstIndex(where: { $0.id == id }) else { return }
    list[i].pinned.toggle()
    try persist(list)
  }
  func describe(_ r: SkillRecipe) -> String {
    let all = model.engine.catalog + r.extras.map(EngineGrant.init)
    return
      ([r.prep?.flow.summary].compactMap { $0 }
      + r.nodes.map { n in all.first(where: { $0.id == n.id })?.tool.name ?? n.id }).joined(
        separator: " → ")
  }
  func title(_ r: SkillRecipe) -> String {
    if let match = SkillCard.templates.first(where: { $0.recipe == r }) { return match.name }
    let labels = describe(r).components(separatedBy: " → ")
    return String(
      (labels.count > 2 ? [labels.first!, labels.last!] : labels).joined(separator: " · ").prefix(
        48))
  }
  func match(_ prompt: String) -> [SavedSkill] {
    let term = prompt.leStrip(#"^(?:小乐[，,\s]*)?(?:请)?(?:帮我)?(?:运行|调用|执行|使用|打开)?技能[：:\s]*"#)
      .trimmingCharacters(in: CharacterSet(charactersIn: "「」“”\" 。"))
    let exact = items.filter { $0.card.name.lowercased() == term.lowercased() }
    if !exact.isEmpty { return exact }
    return items.filter { item in
      term.isEmpty || item.card.name.leHas(term) || term.leHas(item.card.name)
        || item.card.keywords.split(whereSeparator: { " ，,、;；".contains($0) }).contains {
          term.leHas(String($0))
        }
    }
  }
  func picks(_ now: Date = Date(), suggestions: Bool = false) -> [SkillPick] {
    let profile = model.memory.profile
    let planner = model.planner
    guard !model.memory.protected,
      !suggestions
        || (profile.proactive && planner.book.focus == nil && !model.dictation.active
          && !planner.voice.recording)
    else { return [] }
    let hour = Calendar.current.component(.hour, from: now)
    let tray = model.handoff.selection
    let hasTasks = planner.today(now).contains { !$0.event && !$0.done }
    let front = NSWorkspace.shared.frontmostApplication
    let app =
      (front?.processIdentifier == getpid()
      ? model.projects.frontAppPID.flatMap { NSRunningApplication(processIdentifier: $0) } : front)?
      .bundleIdentifier ?? ""
    var patterns = profile.patterns ?? []
    for habit in profile.habits {
      let r: SkillRecipe
      switch habit.kind {
      case .recipe:
        guard let prep = habit.flow.flatMap(SkillPrep.init) else { continue }
        r = .init(prep: prep)
      case .focus: r = .init(minutes: habit.minutes, nodes: [.init("core.focus")])
      case .recap: r = .init(nodes: [.init("core.recap")])
      default: continue
      }
      if !patterns.contains(where: { $0.recipe == r }) {
        patterns.append(.init(recipe: r, samples: habit.samples))
      }
    }
    var picks = [SkillPick]()
    let catalog = model.engine.catalog
    func add(_ card: SkillCard, id: UUID?, dates: [Date]) {
      let r = card.recipe
      let samples = dates.filter { now.timeIntervalSince($0) < 90 * 86400 }
      guard let grants = try? r.grants(catalog), (try? r.inputs(grants)) != nil else { return }
      var score = 0
      var reasons = [String]()
      if let prep = r.prep {
        if (try? prep.flow.validate(tray)) != nil {
          score += 8
          reasons.append("选中的 \(tray.count) 份材料可直接处理")
        } else if id != nil && suggestions {
          return
        }
      }
      let ids = Set(r.nodes.map(\.id))
      if ids.contains("core.today") && hasTasks {
        score += 4
        reasons.append("今天还有待办")
      }
      if ids.contains("core.recap") && hour >= 16 {
        score += 4
        reasons.append("已到工作回顾时段")
      }
      if (app == "com.microsoft.VSCode"
        && !ids.isDisjoint(with: ["link.git", "link.changes", "link.codeState"]))
        || (app == "com.apple.finder" && ids.contains("link.selection"))
        || (["com.apple.Safari", "com.google.Chrome"].contains(app) && ids.contains("link.page"))
      {
        score += 6
        reasons.append("与当前应用匹配")
      }
      if samples.count >= 2 {
        let similar = samples.filter {
          let d = abs(Calendar.current.component(.hour, from: $0) - hour)
          return min(d, 24 - d) <= 1
        }.count
        if id == nil { score += 3 }
        if similar >= 2 {
          score += 3
          reasons.append("常在这个时段使用")
        }
        reasons.append("近 90 天完成 \(samples.count) 次")
        score += min(3, samples.count / 3)
      }
      if id == nil && samples.count < 2 { return }
      guard score > 0 || !suggestions && id == nil else { return }
      let pick = SkillPick(
        card: card, reason: reasons.joined(separator: " · "), saved: id, score: score)
      if (profile.hidden[pick.hintID] ?? .distantPast) <= now { picks.append(pick) }
    }
    let saved = items
    for item in saved {
      add(
        item.card, id: item.id,
        dates: patterns.first(where: { $0.recipe == item.card.recipe })?.samples ?? [])
    }
    if profile.learning {
      for p in patterns where !saved.contains(where: { $0.card.recipe == p.recipe }) {
        add(.init(name: title(p.recipe), recipe: p.recipe), id: nil, dates: p.samples)
      }
    }
    return picks.sorted { $0.score > $1.score }
  }
}

extension LeMemory {
  func learn(_ recipe: SkillRecipe, now: Date = Date()) {
    guard profile.learning, !protected, !model.store.isReadOnly, (try? recipe.validate()) != nil
    else { return }
    update(now: now) { profile in
      var list = profile.patterns ?? []
      var sample = list.first(where: { $0.recipe == recipe }) ?? SkillPattern(recipe: recipe)
      sample.samples.append(now)
      list.removeAll { $0.recipe == recipe }
      profile.patterns = [sample] + list
    }
  }
}
