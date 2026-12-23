import Combine
import Foundation

struct LeHabit: Codable, Identifiable {
  enum Kind: String, Codable { case focus, recipe, recap, scene, project }
  var id: String
  var kind: Kind
  var samples: [Date]
  var minutes = 0
  var flow: HandoffFlow?
  var sceneID: String?
  var projectID: String?
  var label: String {
    switch kind {
    case .focus: "专注 \(minutes) 分钟"
    case .recipe: flow?.summary ?? "工作流"
    case .recap: "回顾今日进度"
    case .scene: "恢复工作现场"
    case .project: "打开工程入口"
    }
  }
  static func sanitized(_ raw: HandoffFlow) -> HandoffFlow? {
    // No file references, input, user-provided names, or replacement strings.
    guard !raw.steps.isEmpty, raw.steps.count <= 16,
      ![.device, .command, .batch].contains(raw.destination),
      !raw.steps.contains(where: { $0.rule.replaces })
    else { return nil }
    let steps = raw.steps.map {
      HandoffStep(op: $0.op, rule: $0.rule, edge: $0.op == .resize ? $0.edge : 1280)
    }
    return HandoffFlow(
      name: String(steps.prefix(3).map(\.title).joined(separator: " · ").prefix(50)), steps: steps,
      destination: raw.destination)
  }
}
struct LeFact: Codable, Identifiable, Equatable {
  var id = UUID()
  var text: String
  var date = Date()
}
struct LeProfile: Codable {
  var facts = [LeFact]()
  var habits = [LeHabit]()
  var hidden = [String: Date]()
  var patterns:[SkillPattern]?
  var learning = true
  var proactive = true
  var preferred: Int?
}
struct LeArchive: Codable {
  var version = 1
  var profiles = [String: LeProfile]()
  var modelID = ""
}
struct LeHint: Identifiable {
  enum Action {
    case create(HandoffFlow)
    case use(HandoffFlow)
    case focus(Int, String?)
    case recap, agenda
    case scene(String)
    case project(String)
  }
  let id: String
  let title: String
  let reason: String
  let action: Action
  var icon: String {
    switch action {
    case .create, .use: "arrow.triangle.branch"
    case .focus: "timer"
    case .recap: "chart.bar"
    case .agenda: "calendar.badge.clock"
    case .scene: "rectangle.3.group"
    case .project: "folder"
    }
  }
}

@MainActor
final class LeMemory: ObservableObject {
  unowned let model: LauncherModel
  @Published private(set) var archive = LeArchive()
  @Published private(set) var error = ""
  private(set) var protected = false
  var space: String { model.store.activeWorkspace.id }
  var profile: LeProfile { archive.profiles[space] ?? LeProfile() }
  var url: URL { model.dataDirectory.appendingPathComponent("xiaole-memory.json") }
  private var sequence:(space:String,recipe:SkillRecipe,at:Date)?
  private var chain: (space: String, ids: [UUID], steps: [HandoffStep], at: Date)?
  init(_ model: LauncherModel) {
    self.model = model
    guard VaultRecord(url).exists() else { return }
    do {
      let loaded = try JSONDecoder().decode(LeArchive.self, from: VaultRecord(url).read())
      guard loaded.version == 1 else { throw WorkspaceError.message("版本不支持") }
      archive = loaded
      var next = loaded
      for key in loaded.profiles.keys { next.profiles[key]?.trim(Date()) }
      if loaded.profiles.values.map({ $0.sampleCount }).reduce(0, +)
        != next.profiles.values.map({ $0.sampleCount }).reduce(0, +)
      {
        _ = persist(next)
      }
    } catch {
      protected = true
      self.error = "记忆文件不可读，原文件已保护，暂停学习。"
    }
  }
  @discardableResult private func persist(_ next: LeArchive) -> Bool {
    guard !protected, !model.store.isReadOnly else {
      error = "记忆只读，未写入修改。"
      return false
    }
    do {
      try VaultRecord(url).write(JSONEncoder().encode(next))

      archive = next
      error = ""
      return true
    } catch {
      self.error = "记忆保存失败，请检查磁盘和权限。"
      return false
    }
  }
  @discardableResult func update(now: Date = Date(), _ change: (inout LeProfile) -> Void) -> Bool {
    var next = archive
    var value = profile
    change(&value)
    value.trim(now)
    next.profiles[space] = value
    if !value.learning { chain = nil;sequence=nil }
    return persist(next)
  }
  func setModel(_ name: String) -> Bool {
    var next = archive
    next.modelID = name.leTrim
    return persist(next)
  }
  func remember(_ raw: String, id: UUID? = nil) throws {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.count <= 300 else {
      throw WorkspaceError.message("请填写 1 至 300 字的记忆。")
    }
    guard !profile.facts.contains(where: { $0.id != id && $0.text == text }) else {
      throw WorkspaceError.message("已经记住这条内容了。")
    }
    guard id == nil ? profile.facts.count < 60 : profile.facts.contains(where: { $0.id == id })
    else { throw WorkspaceError.message("请刷新记忆列表，最多保留 60 条。") }
    guard
      update({ p in
        p.facts.removeAll { $0.id == id }
        p.facts.insert(.init(id: id ?? UUID(), text: text), at: 0)
      })
    else { throw WorkspaceError.message(error) }
  }
  func forget(_ id: String) {
    chain = nil;sequence=nil
    update { p in
      p.habits.removeAll { $0.id == id }
      p.hidden[id] = nil
    }
  }
  func clear() {
    chain = nil;sequence=nil
    update { p in
      p.facts = []
      p.patterns = nil
      p.habits = []
      p.preferred = nil
      p.hidden = [:]
    }
  }
  func hide(_ id: String, until: Date) { update { $0.hidden[id] = until } }
  func record(
    _ kind: LeHabit.Kind, minutes: Int = 0, flow: HandoffFlow? = nil, scene: String? = nil,
    project: String? = nil, now: Date = Date()
  ) {
    guard profile.learning, !protected, !model.store.isReadOnly else { return }
    let safe = flow.flatMap(LeHabit.sanitized)
    guard kind != .recipe || safe != nil, kind != .focus || (1...180).contains(minutes) else {
      return
    }
    var action:SkillRecipe?
    switch kind {
    case .focus:action = .init(minutes:minutes,nodes:[.init("core.focus")])
    case .recap:action = .init(nodes:[.init("core.recap")])
    case .recipe:if let prep=safe.flatMap(SkillPrep.init){action = .init(prep:prep)}
    default:break
    }
    if let action {
      if let last=sequence,last.space==space,(0..<600).contains(now.timeIntervalSince(last.at)),action.prep==nil {
        var pair=last.recipe
        if (try? pair.append(action)) != nil,pair.count>last.recipe.count {learn(pair,now:now)}
      }
      sequence=(space,action,now)
    } else {sequence=nil}
    let key = kind.rawValue + "/" + (safe?.summary ?? scene ?? project ?? String(minutes))
    var h =
      profile.habits.first { $0.id == key }
      ?? LeHabit(
        id: key, kind: kind, samples: [], minutes: minutes, flow: safe, sceneID: scene,
        projectID: project)
    h.samples.append(now)
    update(now: now) { p in
      p.habits.removeAll { $0.id == key }
      p.habits.insert(h, at: 0)
    }
  }
  func delivered(_ flow: HandoffFlow, input: [UUID], output: [UUID], now: Date = Date()) {
    defer { if flow.destination != .tray { chain = nil } }
    guard profile.learning, let safe = LeHabit.sanitized(flow) else {
      chain = nil
      return
    }
    var joined = safe
    if let c = chain, c.space == space, !input.isEmpty, c.ids == input,
      now.timeIntervalSince(c.at) < 600,
      c.steps.map(\.title) != safe.steps.map(\.title), c.steps.count + safe.steps.count <= 16
    {
      joined.steps = c.steps + safe.steps
    }
    record(.recipe, flow: joined, now: now)
    if flow.destination == .tray { chain = (space, output, joined.steps, now) }
  }
  func label(_ habit: LeHabit) -> String {
    if let id = habit.projectID, let project = model.projects.entries.first(where: { $0.id == id })
    {
      return "打开入口 · " + project.title
    }
    if let id = habit.sceneID, let scene = model.desk.scene(id) { return "恢复现场 · " + scene.name }
    return habit.label
  }
  func ranked(_ now: Date) -> [LeHabit] {
    let cal = Calendar.current
    let hour = cal.component(.hour, from: now)
    func score(_ h: LeHabit) -> Int {
      h.samples.reduce(0) { value, date in
        let diff = abs(cal.component(.hour, from: date) - hour)
        return value + (min(diff, 24 - diff) <= 1 ? 3 : 1)
          + (now.timeIntervalSince(date) < 7 * 86400 ? 1 : 0)
      }
    }
    let recent = profile.habits.compactMap { original -> LeHabit? in
      var h = original
      h.samples = original.samples.filter { now.timeIntervalSince($0) < 90 * 86400 }
      return h.samples.count >= 3 ? h : nil
    }
    return recent.map { ($0, score($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
  }
  func focusLength(_ now: Date) -> Int {
    profile.preferred ?? ranked(now).first(where: { $0.kind == .focus })?.minutes
      ?? model.planner.focusMinutes
  }
  func hints(_ now: Date = Date()) -> [LeHint] {
    let p = profile
    let planner = model.planner
    guard p.proactive, !protected, planner.book.focus == nil, !model.dictation.active,
      !planner.voice.recording
    else { return [] }
    let tray = model.handoff
    var result = [LeHint]()
    let tasks = LeAgenda.pending(planner, now: now)
    let hour = Calendar.current.component(.hour, from: now)
    let habits = ranked(now)
    for h in habits {
      let count = h.samples.count
      switch h.kind {
      case .recipe:
        guard let flow = h.flow else { continue }
        let fits = !tray.selection.isEmpty && (try? flow.validate(tray.selection)) != nil
        if let saved = tray.flows.first(where: { $0.summary == flow.summary }) {
          if fits {
            result.append(
              .init(
                id: h.id, title: "运行「\(saved.name)」", reason: "已做过 \(count) 次，接力盘当前选中的材料可直接使用。",
                action: .use(saved)))
          }
        } else {
          result.append(
            .init(
              id: h.id, title: "把重复操作存成工作流", reason: "你做了 \(count) 次 · " + flow.summary,
              action: .create(flow)))
        }
      case .focus:
        guard h.minutes == focusLength(now), let first = tasks.first else { continue }
        result.append(
          .init(
            id: h.id, title: "专注 \(h.minutes) 分钟 · " + first.title,
            reason: "过去选过 \(count) 次这个时长，优先处理待办队首。", action: .focus(h.minutes, first.id)))
      case .recap:
        guard hour >= 16,
          h.samples.last.map({ !Calendar.current.isDate($0, inSameDayAs: now) }) == true
        else { continue }
        result.append(
          .init(id: h.id, title: "回顾今天的工作", reason: "你已生成 \(count) 次回顾，今天还没整理。", action: .recap))
      case .project:
        let cal = Calendar.current
        let days = Set(
          h.samples.filter { date in
            let delta = abs(hour - cal.component(.hour, from: date))
            return min(delta, 24 - delta) <= 1
          }.map { cal.startOfDay(for: $0) })
        guard days.count >= 3, !h.samples.contains(where: { cal.isDate($0, inSameDayAs: now) }),
          let entry = model.projects.entries.first(where: { $0.id == h.projectID })
        else { continue }
        result.append(
          .init(
            id: h.id, title: "打开「\(entry.title)」", reason: "有 \(days.count) 天在这个时段使用过这个入口，今天还没打开。",
            action: .project(entry.id)))
      case .scene:
        guard let id = h.sceneID, let scene = model.desk.scene(id), scene.workspace == space,
          h.samples.last.map({ now.timeIntervalSince($0) > 3600 }) == true
        else { continue }
        result.append(
          .init(
            id: h.id, title: "继续「\(scene.name)」", reason: "你已恢复过 \(count) 次，先核对现场。",
            action: .scene(id)))
      }
    }
    if tasks.count >= 2 {
      result.append(
        .init(
          id: "agenda", title: "给接下来两小时排个计划", reason: "有 \(tasks.count) 项待办，按优先级和截止时间安排，避开已知日程。",
          action: .agenda))
    }
    return result.filter { hint in
      guard (p.hidden[hint.id] ?? .distantPast) <= now else { return false }
      if case .create(let flow) = hint.action {
        return !result.contains { other in
          if case .create(let longer) = other.action {
            return longer.steps.count > flow.steps.count
              && longer.steps.map(\.title).starts(with: flow.steps.map(\.title))
          }
          return false
        }
      }
      return true
    }
  }
}
extension LeProfile {
  var sampleCount: Int { habits.reduce(0) { $0 + $1.samples.count } + (patterns ?? []).reduce(0){$0+$1.samples.count} }
  mutating func trim(_ now: Date) {
    let cutoff = now.addingTimeInterval(-90 * 86400)
    habits = Array(
      habits.compactMap { original -> LeHabit? in
        var h = original
        h.samples = Array(h.samples.filter { $0 >= cutoff }.suffix(50))
        return h.samples.isEmpty ? nil : h
      }.prefix(80))
    if let patterns {
      self.patterns=Array(patterns.compactMap { item -> SkillPattern? in
        let samples=Array(item.samples.filter{$0>=cutoff}.suffix(50))
        return samples.isEmpty ? nil:SkillPattern(recipe:item.recipe,samples:samples)
      }.prefix(80))
    }
    hidden = hidden.filter { $0.value > now }
  }
}
