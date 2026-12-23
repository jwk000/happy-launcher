import AppKit
import Combine

struct KnowledgeDocument: Identifiable, Codable, Sendable {
  var id = UUID()
  var name: String
  var url: String
  var cached: String?
  var refreshed: Date?
  init(_ name: String, address: String) throws {
    var link = LinkRequest(.document)
    link.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
    let u = try link.url()
    guard let host = u.host else { throw WorkspaceError.message("请填写飞书文档或 Wiki 地址。") }
    self.name =
      name.leTrim.isEmpty ? "飞书 · " + u.lastPathComponent : String(name.leTrim.prefix(100))
    url = "https://" + host + u.path
  }
}
struct KnowledgeProject: Identifiable, Codable, Sendable {
  var id = UUID()
  let workspace: String
  var name: String
  var guide = ""
  var folder: KnowledgeRoot?
  var entry: String?
  var repo: KnowledgeRoot?
  var scan: KnowledgeScan?
  var includeCode: Bool?
  var autoIndex: Bool?
  var milestones: [AtlasMilestone]?
  var git: KnowledgeGit?
  var documents = [KnowledgeDocument]()
  var notes = Set<String>()
  var tasks = Set<String>()
  var history = Set<UUID>()
  var skills = Set<UUID>()
  mutating func directory(_ value: KnowledgeRoot?, entry: String? = nil) {
    if value != folder {
      scan = nil
      includeCode = nil
      autoIndex = nil
    }
    folder = value
    self.entry = entry
  }
  mutating func repository(_ value: KnowledgeRoot?) {
    if value != repo { git = nil }
    repo = value
  }
  var binding: KnowledgeBinding { .init(id: id, workspace: workspace, name: name) }
}
struct KnowledgeBinding: Codable, Sendable {
  let id: UUID
  let workspace: String
  let name: String
}
private struct KnowledgeBook: Codable {
  var version = 1
  var active = [String: UUID]()
  var projects = [KnowledgeProject]()
}
struct KnowledgeAction: Identifiable {
  let card: SkillCard
  let reason: String
  var history: UUID?
  var score: Int
  var id: String { card.recipe.key }
}
enum KnowledgeRefresh: Equatable {
  case folder, repo
  case document(UUID)
}

@MainActor final class ProjectKnowledge: ObservableObject {
  unowned let model: LauncherModel
  @Published private var book = KnowledgeBook()
  @Published private(set) var busy: UUID?
  @Published private(set) var error = ""
  private var protected = false
  private var cancellation: ProcessCancellation?
  private var timer: AnyCancellable?
  private var refreshing = false
  let vectors = AtlasVectors()
  private var scanTask: Task<KnowledgeScan, Error>?
  var fetch: @Sendable (LinkRequest, ProcessCancellation) async throws -> LinkResponse = {
    try await LinkFeishu.fetch($0, cancellation: $1)
  }
  var space: String { model.store.activeWorkspace.id }
  var url: URL { model.dataDirectory.appendingPathComponent("xiaole-knowledge.json") }
  var projects: [KnowledgeProject] { book.projects.filter { $0.workspace == space } }
  var current: KnowledgeProject? {
    projects.first { $0.id == book.active[space] } ?? projects.first
  }
  init(_ model: LauncherModel) {
    self.model = model
    guard VaultRecord(url).exists() else { return }
    do {
      let saved = try JSONDecoder().decode(KnowledgeBook.self, from: VaultRecord(url).read())
      guard saved.version == 1, Set(saved.projects.map(\.id)).count == saved.projects.count,
        saved.projects.allSatisfy({ p in Set(p.documents.map(\.id)).count == p.documents.count })
      else { throw WorkspaceError.message("项目索引不可用。") }
      book = saved
    } catch {
      protected = true
      self.error = "项目知识库无法读取，原文件已保护。"
    }
  }
  func project(_ id: UUID) throws -> KnowledgeProject {
    guard let p = projects.first(where: { $0.id == id }) else {
      throw WorkspaceError.message("项目已移除或工作空间已切换。")
    }
    return p
  }
  private func persist(_ next: KnowledgeBook) throws {
    guard !protected, !model.store.isReadOnly else {
      throw WorkspaceError.message("知识库只读，请核对本机权限。")
    }
    let data = try JSONEncoder().encode(next)
    guard data.count < 64 * 1024 * 1024 else {
      throw WorkspaceError.message("知识库已达到 64 MiB，请移除不再需要的缓存。")
    }
    try VaultRecord(url).write(data)
    book = next

  }
  func select(_ id: UUID) throws {
    _ = try project(id)
    var next = book
    next.active[space] = id
    try persist(next)
  }
  @discardableResult func create(
    _ title: String, guide: String = "", folder: KnowledgeRoot? = nil, repo: KnowledgeRoot? = nil,
    entry: String? = nil
  ) throws -> KnowledgeProject {
    let p = KnowledgeProject(
      workspace: space, name: title.leTrim, guide: guide, folder: folder, entry: entry, repo: repo)
    try insert(p)
    return p
  }
  func insert(_ p: KnowledgeProject) throws {
    guard p.workspace == space, !book.projects.contains(where: { $0.id == p.id }) else {
      throw WorkspaceError.message("工作空间或项目已变化。")
    }
    try check(p)
    var next = book
    next.projects.insert(p, at: 0)
    next.active[space] = p.id
    try persist(next)
  }
  private func check(_ p: KnowledgeProject) throws {
    guard !p.name.leTrim.isEmpty, p.name.count <= 64, p.guide.utf8.count <= 32768,
      p.documents.count <= 30,
      !projects.contains(where: { $0.id != p.id && $0.name.leKey == p.name.leKey })
    else { throw WorkspaceError.message("请使用当前空间内唯一的 1–64 字项目名。说明最多 32 KiB，飞书最多 30 份。") }
  }
  func edit(_ id: UUID, _ change: (inout KnowledgeProject) throws -> Void) throws {
    guard let index = book.projects.firstIndex(where: { $0.id == id && $0.workspace == space })
    else { throw WorkspaceError.message("请重新打开项目。") }
    var next = book
    try change(&next.projects[index])
    try check(next.projects[index])
    try persist(next)
  }
  func remove(_ id: UUID) throws {
    _ = try project(id)
    guard !model.goals.active.contains(where: { $0.engine?.project?.id == id }) else {
      throw WorkspaceError.message("项目还有运行中的技能，请先完成或取消任务。")
    }
    if busy == id { stop() }
    var next = book
    next.projects.removeAll { $0.id == id }
    if next.active[space] == id { next.active[space] = nil }
    try persist(next)
  }
  func stop() {
    cancellation?.cancel()
    scanTask?.cancel()
  }
  func startIndexing() {
    guard timer == nil else { return }
    timer = Timer.publish(every: 90, on: .main, in: .common).autoconnect().sink { [weak self] _ in
      Task { @MainActor [weak self] in await self?.pulse() }
    }
  }
  func stopIndexing() {
    timer = nil
    stop()
  }
  func pulse() async {
    guard !refreshing, busy == nil, !protected, !model.store.isReadOnly else { return }
    refreshing = true
    defer { refreshing = false }
    let scope = space
    for p in projects where p.autoIndex == true && p.folder != nil {
      guard space == scope, busy == nil, !Task.isCancelled else { return }
      do { try await refresh(p.id, source: .folder, automatic: true) } catch is CancellationError {
        return
      } catch { self.error = p.name + " · 增量更新未完成，请核对目录。" }
    }
  }
  func refresh(_ id: UUID, source: KnowledgeRefresh, automatic: Bool = false) async throws {
    guard busy == nil else { throw WorkspaceError.message("请等待当前读取完成。") }
    let p = try project(id)
    let token = ProcessCancellation()
    busy = id
    cancellation = token
    defer {
      busy = nil
      cancellation = nil
      scanTask = nil
    }
    func checkCurrent() throws -> KnowledgeProject {
      guard !token.isCancelled, !Task.isCancelled else { throw CancellationError() }
      return try project(id)
    }
    switch source {
    case .folder:
      guard let folder = p.folder else { throw WorkspaceError.message("请先关联工程目录。") }
      let task = Task.detached(priority: .utility) {
        try KnowledgeScan.read(folder, previous: p.scan, code: p.includeCode == true)
      }
      scanTask = task
      let result = try await task.value
      let live = try checkCurrent()
      guard live.folder == folder, live.includeCode == p.includeCode,
        !automatic || live.autoIndex == true
      else { throw CancellationError() }
      if !automatic || result.delta?.modified == true || p.scan == nil {
        try edit(id) { $0.scan = result }
      }
      if error.hasPrefix(p.name + " · 增量") { error = "" }
    case .repo:
      guard let repo = p.repo else { throw WorkspaceError.message("请先选择 Git 根目录。") }
      let result = try await KnowledgeGit.read(repo, token: token)
      guard try checkCurrent().repo == repo else { throw CancellationError() }
      try edit(id) { $0.git = result }
    case .document(let docID):
      guard let doc = p.documents.first(where: { $0.id == docID }) else {
        throw WorkspaceError.message("文档已移除。")
      }
      var request = LinkRequest(.document)
      request.address = doc.url
      _ = try request.url()
      let value = try await fetch(request, token)
      guard [.verified, .attention].contains(value.record.verdict), let text = value.documentBody,
        !text.isEmpty
      else { throw WorkspaceError.message("飞书未返回有效正文。") }
      guard
        let i = try checkCurrent().documents.firstIndex(where: {
          $0.id == docID && $0.url == doc.url
        })
      else { throw CancellationError() }
      try edit(id) {
        $0.documents[i].cached = String(decoding: text.utf8.prefix(131072), as: UTF8.self)
        $0.documents[i].refreshed = Date()
      }
    }
  }
  func tasks(_ p: KnowledgeProject) -> [PlanItem] {
    model.planner.ordered.filter {
      p.tasks.contains($0.id) || (p.entry != nil && $0.project == p.entry)
    }
  }
  func jobs(_ p: KnowledgeProject) -> [GoalJob] {
    model.goals.jobs.filter { p.history.contains($0.id) || $0.engine?.project?.id == p.id }
  }
  func capture(_ job: GoalJob) {
    guard let run = job.engine, let binding = run.project, job.workspace == space,
      job.state == .finished
    else { return }
    let created = run.status.filter {
      $0.status == .verified && ["core.todo", "core.note"].contains($0.choice.tool)
    }
    guard !created.isEmpty else { return }
    do {
      try edit(binding.id) { p in
        for entry in created {
          if case .string(let id) = entry.values["noteID"] { p.notes.insert(id) }
          if case .string(let id) = entry.values["taskID"] { p.tasks.insert(id) }
        }
      }
    } catch { self.error = "新内容已生成，项目关联保存失败。" }
  }
  func overview(_ p: KnowledgeProject) -> String {
    let open = tasks(p).filter { !$0.done && !$0.event }
    let history = jobs(p)
    var lines = ["\(open.count) 项未完成待办 · \(history.filter{$0.state == .finished}.count) 项已完成任务"]
    if let g = p.git {
      lines.append("Git 快照 · \(g.branch) · \(g.changes) 项改动 · \(g.conflicts) 项冲突")
    }
    if let next = open.first { lines.append("下一项 · " + next.title) }
    return lines.joined(separator: "\n")
  }
  func recap(_ p: KnowledgeProject, now: Date = Date()) -> String {
    let all = tasks(p).filter { !$0.event }
    let done = all.filter {
      $0.completed.map { Calendar.current.isDate($0, inSameDayAs: now) } == true
    }
    let open = all.filter { !$0.done }
    let ran = jobs(p).filter {
      $0.state == .finished && Calendar.current.isDate($0.updated, inSameDayAs: now)
    }
    var lines = [p.name + " · 今日回顾", "今日完成 \(done.count) 项"]
    lines += done.prefix(30).map { "✓ " + $0.title }
    lines += ["未完成 \(open.count) 项"] + open.prefix(30).map { "○ " + $0.title }
    lines += ["完成任务 \(ran.count) 项"] + ran.prefix(10).map { $0.title }
    return lines.joined(separator: "\n")
  }
  func hits(_ p: KnowledgeProject) -> [KnowledgeHit] {
    guard p.workspace == space else { return [] }
    var list = [KnowledgeHit]()
    func add(
      _ kind: KnowledgeKind, _ key: String, _ title: String, _ detail: String, _ text: String,
      _ date: Date? = nil
    ) {
      list.append(
        .init(
          kind: kind, key: key, title: title, detail: detail, text: String(text.prefix(131072)),
          date: date))
    }
    if !p.guide.isEmpty { add(.guide, "guide", p.name, "项目说明与工作约定", p.guide) }
    for f in p.scan?.pages ?? [] {
      add(
        f.code == nil ? .file : .code, f.path, URL(fileURLWithPath: f.path).lastPathComponent,
        f.path, f.text, f.modified)
    }
    if let g = p.git {
      add(.git, "status", g.branch + " · \(g.changes) 项变更", "Git 状态快照", g.status, g.date)
      for line in g.commits {
        let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
        if parts.count == 3 {
          add(
            .git, parts[0], parts[2], parts[1] + " · " + String(parts[0].prefix(10)), line,
            g.timestamps?[parts[0]])
        }
      }
    }
    for d in p.documents {
      add(
        .feishu, d.id.uuidString, d.name, d.refreshed == nil ? "仅链接 · 尚未缓存" : d.url,
        d.cached ?? d.url, d.refreshed)
    }
    for n in model.store.data.notes where p.notes.contains(n.id) {
      add(.note, n.id, n.title, "实时便签", n.text)
    }
    for t in tasks(p) {
      add(
        .task, t.id, t.title, t.done ? "已完成" : (t.event ? "日程" : "未完成"), t.memo,
        t.completed ?? t.due)
    }
    for j in jobs(p) { add(.job, j.id.uuidString, j.title, j.state.rawValue, j.summary, j.updated) }
    for s in model.skills.items where p.skills.contains(s.id) {
      add(
        .skill, s.id.uuidString, s.card.name, s.card.keywords, model.skills.describe(s.card.recipe))
    }
    return list
  }
  func suggestions(_ p: KnowledgeProject, query: String = "", hit: KnowledgeHit? = nil)
    -> [KnowledgeAction]
  {
    guard p.workspace == space else { return [] }
    let catalog = model.engine.catalog
    var result = [KnowledgeAction]()
    let terms = KnowledgeQuery(query).terms
    func add(_ card: SkillCard, _ reason: String, _ base: Int, _ history: UUID? = nil) {
      guard let grants = try? card.recipe.grants(catalog), (try? card.recipe.inputs(grants)) != nil
      else { return }
      let text = card.name + " " + card.keywords + " " + model.skills.describe(card.recipe)
      let score = base + terms.filter { text.leHas($0) }.count * 14
      let a = KnowledgeAction(card: card, reason: reason, history: history, score: score)
      if let i = result.firstIndex(where: { $0.id == a.id }) {
        if score > result[i].score { result[i] = a }
      } else {
        result.append(a)
      }
    }
    for item in model.skills.items where p.skills.contains(item.id) {
      add(item.card, "项目已关联", hit?.kind == .skill && hit?.key == item.id.uuidString ? 100 : 15)
    }
    let history = jobs(p).sorted { $0.updated > $1.updated }
    for j in history {
      guard let recipe = SkillRecipe.learned(j) else { continue }
      let selected = hit?.kind == .job && hit?.key == j.id.uuidString
      let related = terms.contains(where: { j.summary.leHas($0) })
      add(
        .init(name: model.skills.title(recipe), recipe: recipe),
        "成功经验 · " + String(j.title.prefix(34)), selected ? 95 : (related ? 39 : 10), j.id)
    }
    if p.repo != nil {
      var nodes = [SkillNode(EngineGrant(.git))]
      let changed = (p.git?.changes ?? 0) > 0
      if changed { nodes.append(SkillNode(EngineGrant(.changes))) }
      add(
        .init(name: "检查项目仓库", keywords: "Git 修改 发布 提交", recipe: .init(nodes: nodes)),
        changed ? "快照有改动，重新检查并列出文件" : "已绑定 Git 根目录", hit?.kind == .git ? 55 : (changed ? 21 : 8))
    }
    if !p.documents.isEmpty {
      add(
        .init(
          name: "读取飞书行动项", keywords: "飞书 文档", recipe: .init(nodes: [.init(EngineGrant(.document))])),
        "需确认后联网读取", hit?.kind == .feishu ? 58 : 4)
    }
    if tasks(p).contains(where: { !$0.done && !$0.event }) {
      add(SkillCard.templates[0], "仅汇总当前项目的今日待办", hit?.kind == .task ? 52 : 12)
    }
    if !history.isEmpty || !tasks(p).isEmpty { add(SkillCard.templates[3], "本项目完成记录和待办", 7) }
    return result.sorted { $0.score > $1.score }
  }
  func prepare(_ grants: [EngineGrant], in p: KnowledgeProject, hit: KnowledgeHit?) throws
    -> [EngineGrant]
  {
    let live = try project(p.id)
    guard live.folder == p.folder, live.repo == p.repo else {
      throw WorkspaceError.message("项目关联已更改，请重新选择。")
    }
    return try grants.map { value in
      var g = value
      guard var link = g.link, link.inputFrom == nil else { return g }
      if [.git, .changes].contains(link.action), let root = p.repo {
        try link.bind(root.resolve())
      } else if link.action.needsFile, let folder = p.folder {
        if let hit, [.file, .code].contains(hit.kind), !link.action.folderOnly {
          try link.bind(folder.file(hit.key))
        } else {
          try link.bind(folder.resolve())
        }
      } else if link.action == .document {
        let doc =
          live.documents.first(where: { $0.id.uuidString == hit?.key })
          ?? (live.documents.count == 1 ? live.documents.first : nil)
        if let doc { link.address = doc.url }
      }
      g.link = link
      return g
    }
  }
}

extension ProjectKnowledge {
  static func intent(_ text: String) -> String? {
    let prefix =
      #"^(?:打开|看看|查看|搜索|查询|检索|查一下|查找|查|问问)?(?:AI工作空间|AI 工作空间|项目问答|项目知识库|知识库|项目知识|项目经验|项目技能|查项目|项目搜索|项目上下文)[：:\s]*"#
    guard !text.leMatch(prefix).isEmpty else { return nil }
    return text.leStrip(prefix).leTrim
  }
  func context(_ query: String) -> (KnowledgeProject?, String) {
    if query.hasPrefix("「"), let name = query.leQuoted, let end = query.firstIndex(of: "」") {
      return (projects.first { $0.name == name }, String(query[query.index(after: end)...]).leTrim)
    }
    return (current, query)
  }
  func suggestedContext() -> KnowledgeProject? {
    let paths = [
      model.projects.selected?.resource?.location, model.git.selected?.resource.location,
    ].compactMap { $0 }
    for path in paths {
      let candidates = projects.filter { p in
        [p.folder, p.repo].compactMap { $0 }.contains { root in
          path == root.path || path.hasPrefix(root.path + "/")
        }
      }
      if candidates.count == 1 { return candidates.first }
    }
    return nil
  }
  func search(_ p: KnowledgeProject, _ query: String, kind: KnowledgeKind? = nil) async
    -> [KnowledgeHit]
  {
    let records = hits(p).filter { kind == nil || $0.kind == kind }
    let task = Task.detached(priority: .userInitiated) { KnowledgeQuery(query).rank(records) }
    return await withTaskCancellationHandler(
      operation: { await task.value }, onCancel: { task.cancel() })
  }
}
