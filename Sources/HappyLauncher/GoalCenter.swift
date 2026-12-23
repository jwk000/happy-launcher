import AppKit
import Combine

@MainActor
final class GoalCenter: ObservableObject {
  unowned let model: LauncherModel
  @Published private(set) var book = GoalBook()
  @Published private(set) var notice = ""
  @Published var draft: GoalJob?
  @Published var goal = ""
  @Published var selected: UUID?
  @Published var editing = false
  @Published var comments = ""
  @Published var actionLines = ""
  @Published private(set) var alertID: UUID?
  @Published private(set) var working: UUID?
  private var clock: AnyCancellable?
  private var workspaceChanges: AnyCancellable?
  private var shown = Set<UUID>()
  private var expires = Date.distantPast
  private var protected = false
  private var linkToken: ProcessCancellation?
  private var timerJob: Task<Void, Never>?
  var space: String { model.store.activeWorkspace.id }
  var jobs: [GoalJob] { book.jobs.filter { $0.workspace == space } }
  var current: GoalJob? { jobs.first { $0.id == selected } ?? jobs.first }
  var active: [GoalJob] { jobs.filter { !$0.state.terminal } }
  var attention: GoalJob? { active.first { $0.state.needsUser } ?? active.first }
  var root: URL {
    model.dataDirectory.appendingPathComponent("continuous-goals", isDirectory: true)
  }
  var index: URL { root.appendingPathComponent("goals.json") }
  func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
  init(_ model: LauncherModel) {
    self.model = model
    workspaceChanges = model.store.$data.map { data in
      data.workspaces.first(where: { $0.id == data.activeWorkspaceID })?.id
        ?? data.workspaces.first?.id
    }.removeDuplicates().dropFirst().sink { [weak self] _ in
      guard let self else { return }
      self.model.engine.stopAll()
      self.draft = nil
      self.goal = ""
      self.comments = ""
      self.actionLines = ""
      self.selected = nil
      self.editing = false
      if self.alertID != nil { self.dismissAlert() }
      Task { @MainActor [weak self] in
        guard let self, let job = self.attention ?? self.jobs.first else { return }
        self.select(job.id)
      }
    }
    guard VaultRecord(index).exists() else { return }
    do {
      let stored = try JSONDecoder().decode(GoalBook.self, from: VaultRecord(index).read())
      guard stored.version == 1, Set(stored.jobs.map(\.id)).count == stored.jobs.count,
        stored.jobs.allSatisfy({ job in
          !job.steps.isEmpty && job.cursor >= 0 && job.cursor <= job.steps.count
            && (job.state.terminal || job.current != nil)
            && Set(job.steps.map(\.id)).count == job.steps.count
        })
      else { throw WorkspaceError.message("任务数据不完整") }
      book = stored
      if let job = attention ?? jobs.first { select(job.id) }
    } catch {
      protected = true
      notice = "持续任务文件读取失败，原文件已保护。"
    }
  }
  func start() {
    guard clock == nil else { return }
    clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
      guard let self else { return }
      remind()
      guard timerJob == nil else { return }
      timerJob = Task { [weak self] in
        await self?.tick()
        self?.timerJob = nil
      }
    }
  }
  private func persist(_ next: GoalBook) throws {
    guard !protected, !model.store.isReadOnly else {
      throw WorkspaceError.message("当前持续任务只读，无法保存进度。")
    }
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try VaultRecord(index).write(JSONEncoder().encode(next))
    book = next
  }
  @discardableResult func write(_ value: GoalJob) -> Bool {
    do {
      var next = book
      var job = value
      job.updated = Date()
      if let i = next.jobs.firstIndex(where: { $0.id == value.id }) {
        if next.jobs[i].state != job.state || next.jobs[i].cursor != job.cursor {
          shown.remove(value.id)
          job.snooze = nil
        }
        next.jobs[i] = job
      } else {
        next.jobs.insert(job, at: 0)
      }
      let learning = job.state == .finished && job.workspace == space && !book.jobs.contains(where:{$0.id==job.id && $0.state == .finished})
      try persist(next)
      if learning,job.engine?.project != nil {model.knowledge.capture(job)}
      if learning,model.memory.profile.learning,let recipe=SkillRecipe.learned(job) {model.memory.learn(recipe)}
      if alertID == job.id && !job.state.needsUser { dismissAlert() }
      return true
    } catch {
      notice = "未保存进度 · " + error.localizedDescription
      return false
    }
  }
  func begin(_ input: String = "") {
    goal = input
    draft = nil
    editing = true
    notice = ""
    comments = ""
    actionLines = ""
  }
  func plan(_ input: String, imported: [PlanItem] = []) {
    begin(input)
    do { draft = try GoalPlan.build(input, model: model, imported: imported) } catch {
      notice = error.localizedDescription
    }
  }
  func importPlan(_ center: XiaoLe) {
    guard !center.active, center.canRun, center.snapshot.workspace == space,
      center.steps.allSatisfy({ $0.verb == .task && $0.target.isEmpty && $0.repeatMode == .none })
    else {
      notice = "只能接管当前空间的普通待办计划。"
      return
    }
    let items = center.steps.map {
      PlanItem(title: $0.title, priority: $0.priority, due: $0.when, alert: $0.when)
    }
    plan(center.prompt, imported: items)
    if draft != nil {
      center.goalMode = true
      center.invalidate()
    }
  }
  func add(_ step: GoalStep) {
    guard var d = draft, d.steps.count < 24 else { return }
    let i = d.steps.firstIndex { $0.op == .review } ?? d.steps.count
    d.steps.insert(step, at: step.op == .project || step.op == .app ? 0 : i)
    draft = d
  }
  func bindTray() {
    guard var value = draft else { return }
    let selected = model.handoff.selection
    guard (1...20).contains(selected.count) else {
      notice = "请先在接力盘选择 1 到 20 项材料。"
      return
    }
    do {
      var count = 0
      for i in value.steps.indices where value.steps[i].op.material {
        let op = value.steps[i].op
        var items = selected
        if op == .files || op == .list { items = items.filter { !$0.kind.isImage } }
        if op == .pictures || op == .ocr { items = items.filter { $0.kind.isImage } }
        if items.isEmpty || ((op == .pictures || op == .files) && items.count != 2) { continue }
        // Memory images are only encoded after explicit per-step approval.
        if items.contains(where: { $0.kind == .image }) { continue }
        value.steps[i].materials = try items.map { try SceneMaterial($0, in: folder(value.id)) }
        count += 1
      }
      draft = value
      notice = count == 0 ? "没有可预先关联的文件或文字。内存图片可在开始后逐步选择。" : ""
    } catch { notice = error.localizedDescription }
  }
  func launch() {
    guard let value = draft, value.workspace == space, !value.steps.isEmpty,
      !value.title.leTrim.isEmpty,
      value.steps.allSatisfy({
        !$0.title.leTrim.isEmpty && $0.tasks.allSatisfy { !$0.title.leTrim.isEmpty }
      }),
      !book.jobs.contains(where: { $0.id == value.id })
    else {
      notice = "请核对步骤和当前工作空间。"
      return
    }
    for step in value.steps {
      if let link = step.link, let source = link.inputFrom {
        guard
          value.steps.prefix(while: { $0.id != step.id }).contains(where: {
            $0.link?.action == source
          })
        else {
          notice = "缺少上一步的材料来源，请重新拆解。"
          return
        }
      } else if let link = step.link {
        do { try link.validate(model.commands.commands) } catch {
          notice = error.localizedDescription
          return
        }
      }
      if step.op == .wait && !step.tasks.isEmpty
        && !step.tasks.allSatisfy({ model.planner.item($0.id) == $0 })
      {
        notice = "所选待办已变化，请重新规划。"
        return
      }
      if let invalid = step.materials.first(where: { $0.issue(in: folder(value.id)) != nil }) {
        notice = invalid.name + " 已变化，请重新关联。"
        return
      }
      if let recipe = step.flow, !model.handoff.flows.contains(recipe) {
        notice = "工作流已变化，请重新选择。"
        return
      }
    }
    guard model.store.flush() else {
      notice = "无法保存工作空间。"
      return
    }
    guard write(value) else { return }
    draft = nil
    editing = false
    select(value.id)
  }
  func select(_ id: UUID) {
    selected = id
    editing = false
    comments = ""
    actionLines = ""
    notice = ""
    if let job = jobs.first(where: { $0.id == id }), let step = job.current, step.op == .tasks {
      actionLines = step.tasks.map(\.title).joined(separator: "\n")
    }
  }
  func openTask(_ id: UUID? = nil) {
    if let id {
      if current?.id != id || editing { select(id) }
      if alertID == id { dismissAlert() }
    } else if current == nil && draft == nil && !editing {
      begin()
    }
    model.assistant.goalMode = true
  }
  func show(_ id: UUID? = nil) {
    openTask(id)
    model.desktop.show(.assistant)
  }
  func change(_ id: UUID, to state: GoalState) {
    guard var job = jobs.first(where: { $0.id == id }), !job.state.terminal else { return }
    if state == .running {
      guard [.paused, .blocked].contains(job.state), working != id else { return }
      if job.current?.op.material == true && job.state == .blocked {
        job.steps[job.cursor].materials = []
      }
    } else if state != .paused && state != .cancelled {
      return
    }
    if job.engine != nil {model.engine.stop(id)}
    if working == id { linkToken?.cancel() }
    job.state = state
    job.detail = state == .cancelled ? "已停止后续步骤，已生成的内容保留。" : ""
    if write(job) { notice = "" }
  }
  func remove(_ id: UUID) {
    guard working != id, jobs.contains(where: { $0.id == id && $0.state.terminal }) else { return }
    do {
      var next = book
      let removed = next.jobs.first { $0.id == id }
      next.jobs.removeAll { $0.id == id }
      try persist(next)
      for step in removed?.steps ?? [] {
        for item in step.materials where item.file == nil && item.text == nil {
          try VaultRecord(item.imageURL(folder(id))).remove()
        }
        if step.op == .textEdit { try VaultRecord(folder(id).appendingPathComponent(step.key + ".txt")).remove() }
      }
      if FileManager.default.fileExists(atPath: folder(id).path) {
        try FileManager.default.removeItem(at: folder(id))
      }
      if let next = jobs.first { select(next.id) } else { begin() }
    } catch { notice = "清理记录失败 · " + error.localizedDescription }
  }
  func snooze(_ id: UUID, now: Date = Date()) {
    guard var job = jobs.first(where: { $0.id == id }), job.state.needsUser else { return }
    job.snooze = now.addingTimeInterval(600)
    if write(job) {
      shown.remove(id)
      if alertID == id { dismissAlert() }
    }
  }
  func dismissAlert() {
    alertID = nil
    model.desktop.close(.goalAlert)
  }
  func remind(now: Date = Date()) {
    guard clock != nil else { return }
    let quiet =
      model.planner.book.focus != nil || model.studio.capturing || model.studio.scrolling.active
      || model.dictation.active || model.assistant.voice.active || model.planner.voice.recording
      || model.startVisible || !model.desktop.hidden.isEmpty || NSApp.modalWindow != nil
      || model.desktop.panels[.nudge] != nil
    if let id = alertID {
      if quiet || now >= expires || !active.contains(where: { $0.id == id && $0.state.needsUser }) {
        if quiet { shown.remove(id) }
        dismissAlert()
      }
      return
    }
    guard !quiet,
      let job = active.first(where: {
        $0.state.needsUser && ($0.snooze ?? .distantPast) <= now && !shown.contains($0.id)
      })
    else { return }
    if model.assistant.goalMode && !editing && current?.id == job.id
      && model.desktop.panels[.assistant]?.isVisible == true
    {
      return
    }
    shown.insert(job.id)
    alertID = job.id
    expires = now.addingTimeInterval(24)
    model.desktop.goalPrompt()
  }
  private func done(_ job: inout GoalJob, _ text: String) {
    job.steps[job.cursor].output = text
    job.steps[job.cursor].ended = Date()
    job.cursor += 1
    job.state = job.current == nil ? .finished : .running
    job.detail = ""
  }
  private func failed(_ job: GoalJob, _ text: String) {
    guard var live = jobs.first(where: { $0.id == job.id }), live.cursor == job.cursor,
      live.state == job.state
    else { return }
    live.state = .blocked
    live.detail = text
    write(live)
  }
  func attach(_ id: UUID, items: [HandoffItem]) async {
    guard var job = jobs.first(where: { $0.id == id }), job.state == .input, let step = job.current,
      step.op.material, working == nil
    else { return }
    working = id
    defer { working = nil }
    do {
      let values = try HandoffItem.checked(items)
      guard values.count <= 20 else { throw WorkspaceError.message("一次最多处理 20 项。") }
      let dir = folder(id)
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let data = try await Task.detached { try values.map { try SceneMaterial($0, in: dir) } }.value
      guard jobs.contains(where: { $0.id == id && $0.state == .input && $0.current?.id == step.id })
      else { return }
      job.steps[job.cursor].materials = data
      job.state = .running
      job.detail = ""
      if write(job) { notice = "" }
    } catch { notice = error.localizedDescription }
  }
  func choose(_ id: UUID) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    guard panel.runModal() == .OK else { return }
    do {
      let items = try HandoffItem.files(panel.urls, source: "持续任务")
      Task { await attach(id, items: items) }
    } catch { notice = error.localizedDescription }
  }
  func decide(
    _ id: UUID, stepID: UUID, comment: String = "", rework: Bool = false, lines: String = ""
  ) {
    guard var job = jobs.first(where: { $0.id == id }), job.state == .decision,
      let step = job.current, step.id == stepID
    else { return }
    if step.op == .review, job.cursor > 0, job.steps[job.cursor - 1].op == .wait,
      job.steps[job.cursor - 1].output.hasPrefix("已完成"),
      job.steps[job.cursor - 1].tasks.contains(where: { model.planner.item($0.id)?.done != true })
    {
      job.cursor -= 1
      job.steps[job.cursor].ended = nil
      job.steps[job.cursor].output = ""
      job.state = .running
      job.detail = ""
      write(job)
      notice = "关联待办已变动，正在重新检查。"
      return
    }
    switch step.op {
    case .review:
      if rework {
        guard !comment.leTrim.isEmpty, job.steps.count < 60 else {
          notice = "请填写具体问题，最多保留 60 个步骤。"
          return
        }
        var follow = GoalStep(.tasks, "复核问题")
        follow.tasks = [PlanItem(title: comment.leTrim)]
        var followups = [follow, GoalStep(.wait)]
        if job.cursor > 0, var link = job.steps[job.cursor - 1].link,
          [.changes, .git].contains(link.action)
        {
          link.action = .git
          link.derived = false
          followups.append(link.step)
        }
        followups.append(GoalStep(.review, "请复核问题处理结果"))
        guard job.steps.count + followups.count <= 60 else {
          notice = "已达到步骤上限，请拆分任务。"
          return
        }
        job.steps.insert(contentsOf: followups, at: job.cursor + 1)
      }
      done(&job, (rework ? "需跟进 · " : "已确认 · ") + (comment.leTrim.isEmpty ? "通过" : comment.leTrim))
    case .revision:
      do {
        let current = try revisionText(job)
        guard current == step.output else {
          job.steps[job.cursor].output = current
          job.detail = "副本再次修改，请核对最新版本。"
          write(job)
          return
        }
        if let url = draftURL(job) { try? FileManager.default.removeItem(at: url) }
        done(&job, current)
      } catch {
        failed(job, error.localizedDescription)
        return
      }
    case .tasks:
      let titles = lines.split(whereSeparator: \.isNewline).map { String($0).leTrim }.filter {
        !$0.isEmpty
      }
      guard (1...30).contains(titles.count), titles.allSatisfy({ $0.count <= 300 }),
        Set(titles).count == titles.count
      else {
        notice = "请保留 1–30 条不重复的待办，每条最多 300 字。"
        return
      }
      let values = titles.map { name in
        step.tasks.first(where: { $0.title == name }) ?? PlanItem(title: name)
      }
      guard !values.contains(where: { ($0.due ?? .distantFuture) <= Date() }) else {
        notice = "待办时间已过，请更改标题以移除旧时间。"
        return
      }
      job.steps[job.cursor].tasks = values
      job.steps[job.cursor].attempted = true
      job.state = .running
    default:
      guard step.op.external else { return }
      if step.attempted && !rework {
        done(&job, "已由你核实外部操作完成")
      } else {
        guard working == nil else { return }
        job.steps[job.cursor].attempted = true
        job.state = .running
        guard write(job) else { return }
        working = id
        let value = job
        Task { await self.external(value) }
        return
      }
    }
    if write(job) {
      comments = ""
      actionLines = ""
      notice = ""
    }
  }
  func tick(now: Date = Date()) async {
    guard working == nil, !protected, !model.store.isReadOnly else { return }
    for var job in active where job.state == .running || job.state == .tracking {
      guard let step = job.current, job.workspace == space,
        jobs.contains(where: { $0.id == job.id && $0.updated == job.updated })
      else { continue }
      if job.engine != nil && step.op == .intelligent {
        model.engine.schedule(job)
        continue
      }
      working = job.id
      defer { working = nil }
      do {
        if step.op == .connector, let link = step.link {
          let previous = job.cursor > 0 ? job.steps[job.cursor - 1] : nil
          if link.derived && link.action == .changes && previous?.link?.action == .git
            && previous?.link?.identity == link.identity && previous?.link?.path == link.path
            && previous?.receipt?.verdict == .attention && !step.attempted
          {
            job.steps[job.cursor].attempted = true
            guard write(job) else { return }
            await performLink(job, request: link, checkOnly: false)
            continue
          }
          job.state = .decision
          job.detail = step.attempted ? "上次调用结果未核实，请先检查，避免重复执行。" : link.action.explanation
        } else if step.op.material {
          if step.materials.isEmpty {
            job.state = .input
            job.detail = step.op.instruction
          } else {
            if let recipe = step.flow, !model.handoff.flows.contains(recipe) {
              throw WorkspaceError.message("原工作流已更改，请核对后重新创建任务。")
            }
            let dir = folder(job.id)
            let text = try await Task.detached(priority: .utility) {
              try GoalWork.analyze(step, folder: dir)
            }.value
            guard
              jobs.contains(where: {
                $0.id == job.id && $0.state == .running && $0.current?.id == step.id
              })
            else { continue }
            done(&job, text)
            if step.op == .meeting, job.current?.op == .tasks {
              job.steps[job.cursor].tasks = text.split(whereSeparator: \.isNewline).map {
                PlanItem(title: String($0))
              }
            }
          }
        } else if step.op.external || step.op == .review || (step.op == .tasks && !step.attempted) {
          job.state = .decision
          job.detail = step.attempted ? "上次调用的结果未能记录，请检查外部应用。不会自动重试。" : step.op.instruction
          if step.op == .tasks && current?.id == job.id {
            actionLines = step.tasks.map(\.title).joined(separator: "\n")
          }
        } else if step.op == .tasks {
          let items = step.tasks
          guard !items.isEmpty, job.steps.indices.contains(job.cursor + 1),
            job.steps[job.cursor + 1].op == .wait
          else { throw WorkspaceError.message("待办计划不完整。") }
          let missing = items.filter { model.planner.item($0.id) == nil }
          if !missing.isEmpty {
            guard model.planner.change({ $0.plans.insert(contentsOf: missing, at: 0) }) else {
              throw WorkspaceError.message(model.planner.notice)
            }
          }
          job.steps[job.cursor + 1].tasks = items
          done(&job, items.map(\.title).joined(separator: "\n"))
        } else if step.op == .wait {
          let ids = step.tasks.map(\.id)
          let linked = ids.compactMap { model.planner.item($0) }
          guard !ids.isEmpty, linked.count == ids.count else {
            throw WorkspaceError.message("关联待办已被删除，请核对后手动结束跟踪或取消任务。")
          }
          let count = linked.filter(\.done).count
          if count == linked.count {
            done(&job, "已完成 \(count) 项")
          } else {
            let info = "已完成 \(count)/\(linked.count) 项"
            if job.state == .tracking && job.detail == info { continue }
            job.state = .tracking
            job.detail = info
          }
        } else if step.op == .revision {
          let content = try revisionText(job)
          let initial = job.steps[job.cursor - 1].output
          if content == initial {
            if job.state == .tracking { continue }
            job.state = .tracking
            job.detail = step.op.instruction
          } else {
            job.state = .decision
            job.detail = "发现新版本，确认后将按以下内容生成报告。"
            job.steps[job.cursor].output = content
          }
        } else if step.op == .timer {
          let due = step.until ?? now.addingTimeInterval(Double(step.minutes) * 60)
          if due > now {
            if job.state == .tracking { continue }
            job.steps[job.cursor].until = due
            job.state = .tracking
            job.detail = due.formatted() + " 后继续"
          } else {
            done(&job, "已到 " + due.formatted())
          }
        } else if step.op == .note {
          guard !model.store.isReadOnly else { throw WorkspaceError.message("便签只读。") }
          if !model.store.data.notes.contains(where: { $0.id == step.key }) {
            let note = NoteDocument(
              id: step.key,
              title: "任务报告 · "
                + String(job.title.leStrip(#"https?://[^\s，。；、「」]+"#, "[链接]").prefix(35)),
              text: job.summary)
            model.store.update { $0.notes.insert(note, at: 0) }
          }
          guard model.store.flush() else { throw WorkspaceError.message(model.store.errorMessage) }
          done(&job, "已生成本地便签")
        }
        if !write(job) { return }
      } catch { failed(job, error.localizedDescription) }
    }
  }
  func finishTracking(_ id: UUID) {
    guard var job = jobs.first(where: { $0.id == id }), job.state == .blocked,
      job.current?.op == .wait
    else { return }
    done(&job, "人工结束跟踪，未自动判定待办完成")
    write(job)
  }
  func draftURL(_ job: GoalJob) -> URL? {
    guard job.cursor > 0, job.current?.op == .revision, job.steps[job.cursor - 1].op == .textEdit
    else { return nil }
    return try? TemporaryExchange.folder().appendingPathComponent(job.steps[job.cursor - 1].key + ".txt")
  }
  private func readDraft(_ url: URL, job: GoalJob) throws -> String {
    let saved = VaultRecord(folder(job.id).appendingPathComponent(url.lastPathComponent))
    if !FileManager.default.fileExists(atPath: url.path) {
      let bytes = try saved.read()
      guard let text = String(data: bytes, encoding: .utf8), !text.leTrim.isEmpty else {
        throw WorkspaceError.message("修订副本无法读取。")
      }
      return text
    }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw WorkspaceError.message("无法读取任务副本，请检查文件后重试。") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
      let data = try handle.read(upToCount: 1024 * 1024 + 1), data.count <= 1024 * 1024,
      let text = String(data: data, encoding: .utf8), !text.leTrim.isEmpty
    else {
      throw WorkspaceError.message("请保存不超过 1 MiB 的非空 UTF-8 文本副本。")
    }
    if !saved.exists() || (try? saved.read()) != data { try saved.write(data) }
    return text
  }
  private func revisionText(_ job: GoalJob) throws -> String {
    guard let url = draftURL(job) else { throw WorkspaceError.message("找不到修订副本。") }
    return try readDraft(url, job: job)
  }
  func revealDraft(_ job: GoalJob) {
    guard let url = draftURL(job) else { return }
    do {
      let current = try revisionText(job)
      if !FileManager.default.fileExists(atPath: url.path) { try PrivateFile.write(Data(current.utf8), to: url) }
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } catch { notice = error.localizedDescription }
  }
  func saveOpenDrafts() throws {
    for job in book.jobs {
      if let url = draftURL(job), FileManager.default.fileExists(atPath: url.path) { _ = try revisionText(job) }
    }
  }
  func inspectRevision(_ id: UUID) {
    guard var job = jobs.first(where: { $0.id == id }), job.state == .tracking,
      job.current?.op == .revision
    else { return }
    do {
      job.steps[job.cursor].output = try revisionText(job)
      job.state = .decision
      job.detail = "请核对当前副本，确认后生成报告。"
      write(job)
    } catch { failed(job, error.localizedDescription) }
  }
  private func external(_ job: GoalJob) async {
    defer { working = nil }
    guard var copy = jobs.first(where: { $0.id == job.id && $0.state == .running }),
      let step = copy.current, job.current?.id == step.id
    else { return }
    do {
      var outcome = "已请求打开"
      switch step.op {
      case .app:
        guard let path = step.path, let bundle = step.bundle, !bundle.isEmpty,
          Bundle(path: path)?.bundleIdentifier == bundle
        else { throw WorkspaceError.message("应用入口已变化。") }
        _ = try await NSWorkspace.shared.openApplication(
          at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration())
      case .project:
        guard let entry = step.project, model.projects.entries.contains(entry),
          !model.projects.opening
        else { throw WorkspaceError.message("工程入口已变化或正在打开。") }
        try await withCheckedThrowingContinuation { (back: CheckedContinuation<Void, Error>) in
          model.projects.open(entry, failure: { back.resume(throwing: WorkspaceError.message($0)) })
          { back.resume() }
        }
      case .device:
        guard !model.handoff.busy, model.handoff.draft == nil, model.devices.composerDeviceID == nil
        else { throw WorkspaceError.message("已有设备草稿，请先处理。") }
        model.handoff.draft = HandoffDraft(items: [.init(.text(copy.summary), "持续任务")])
        model.manage(.handoff)
        outcome = "已准备草稿，未发送"
      case .textEdit:
        let dir = try TemporaryExchange.folder()
        let url = dir.appendingPathComponent(step.key + ".txt")
        let draftText = copy.summary
        guard draftText.utf8.count <= 1024 * 1024 else {
          throw WorkspaceError.message("报告超过 1 MiB，请缩小材料范围。")
        }
        if !FileManager.default.fileExists(atPath: url.path) {
          let record = VaultRecord(folder(job.id).appendingPathComponent(url.lastPathComponent))
          let content = record.exists() ? try record.read() : Data(draftText.utf8)
          try PrivateFile.write(content, to: url)
        }
        _ = try readDraft(url, job: job)
        guard
          let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        else { throw WorkspaceError.message("找不到文本编辑。") }
        _ = try await NSWorkspace.shared.open(
          [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        outcome =
          copy.steps.dropFirst(copy.cursor + 1).first?.op == .revision ? draftText : "已将报告副本交给文本编辑"
      default: return
      }
      guard
        jobs.contains(where: {
          $0.id == job.id && $0.state == .running && $0.current?.id == step.id
        })
      else { return }
      done(&copy, outcome)
      write(copy)
    } catch { failed(job, error.localizedDescription) }
  }
}

extension GoalCenter {
  func composeLink(_ action: LinkAction, append: Bool = false) {
    let req = LinkRequest(action)
    if append, draft != nil {
      add(req.step)
      return
    }
    begin(req.title)
    draft = GoalJob(
      workspace: space, title: req.title,
      steps: [req.step, GoalStep(.review, "核对工具执行结果"), GoalStep(.note)])
    model.assistant.goalMode = true
  }
  func updateLink(_ id: UUID, _ value: LinkRequest) {
    guard let i = draft?.steps.firstIndex(where: { $0.id == id }) else { return }
    let previous = draft?.steps[i].link?.path
    draft?.steps[i].link = value
    notice = ""
    if let snapshot = draft, [.git, .changes].contains(value.action), !value.path.isEmpty {
      for j in snapshot.steps.indices where j != i {
        if var r = snapshot.steps[j].link,
          [.codeOpen, .directory, .reveal, .inspect, .changes].contains(r.action),
          r.inputFrom == nil, r.path.isEmpty || r.path == previous
        {
          r.path = value.path
          r.identity = value.identity
          draft?.steps[j].link = r
        }
      }
    }
  }
  func linkError(_ text: String) { notice = text }
  func verifyManually(_ id: UUID, _ stepID: UUID, note: String) {
    guard var job = jobs.first(where: { $0.id == id }), job.state == .decision,
      let step = job.current, step.id == stepID, step.link != nil, step.attempted,
      !note.leTrim.isEmpty, working != id
    else { return }
    if job.steps.dropFirst(job.cursor + 1).contains(where: {
      $0.link?.inputFrom == step.link?.action
    }) {
      notice = "下一步需要实际读取结果，请重新读取。"
      return
    }
    let message = "人工核实 · " + String(note.leTrim.prefix(500))
    job.steps[job.cursor].receipt = LinkReceipt(verdict: .manual, text: message)
    done(&job, message)
    if write(job) {
      notice = ""
      comments = ""
    }
  }
  func invoke(_ id: UUID, _ stepID: UUID, checkOnly: Bool = false) {
    guard working == nil, var job = jobs.first(where: { $0.id == id }), job.state == .decision,
      let step = job.current, step.id == stepID, let req = step.link
    else { return }
    if checkOnly && ![.reveal, .codeOpen, .directory, .visit, .lark].contains(req.action) {
      return
    }
    do { try req.validate(model.commands.commands) } catch {
      notice = error.localizedDescription
      return
    }
    job.state = .running
    job.detail = checkOnly ? "正在复查目标状态…" : "正在调用 " + req.title
    job.steps[job.cursor].attempted = true
    guard write(job) else { return }
    notice = ""
    working = id
    let submitted = job
    Task {
      defer { self.working = nil }
      await self.performLink(submitted, request: req, checkOnly: checkOnly)
    }
  }
  private func performing(_ job: GoalJob) -> Bool {
    jobs.contains(where: {
      $0.id == job.id && $0.current?.id == job.current?.id && $0.state == .running
    })
  }
  private func performLink(_ job: GoalJob, request req: LinkRequest, checkOnly: Bool) async {
    guard performing(job), let step = job.current else { return }
    let token = ProcessCancellation()
    linkToken = token
    let watchdog = Task {
      try? await Task.sleep(for: .seconds(req.action == .command ? 180 : 60))
      if !Task.isCancelled { token.cancel() }
    }
    defer {
      watchdog.cancel()
      linkToken = nil
    }
    let result: LinkResponse
    do {
      try req.validate(model.commands.commands)
      switch req.action {
      case .inspect: result = try await Task.detached { try LinkLocal.inspect(req.resolve()) }.value
      case .git, .changes: result = try await LinkLocal.git(req, cancellation: token)
      case .command:
        guard !model.commands.isRunning else { throw WorkspaceError.message("已有命令执行中，请稍后再试。") }
        result = try await LinkLocal.command(
          req.command(model.commands.commands), cancellation: token)
      case .agenda, .book:
        result = try await LinkSchedule.run(
          req, id: step.id, planner: model.planner,
          allowed: { self.performing(job) && !token.isCancelled })
      case .document: result = try await LinkFeishu.fetch(req, cancellation: token)
      default: result = try await LinkDesktop.run(req, token: token, checkOnly: checkOnly)
      }
    } catch {
      let detail: String
      if token.isCancelled {
        detail = "调用已停止或超时，请核实实际状态。"
      } else if req.action == .git || req.action == .changes {
        detail = "无法读取 Git 状态。请核实所选目录是有效仓库根目录，且 Git 可用。"
      } else if let known = error as? WorkspaceError {
        detail = known.localizedDescription
      } else {
        detail = "暂时无法完成操作，请检查目标与权限。"
      }
      applyLink(job, LinkResponse(.failure, detail))
      return
    }
    applyLink(job, result)
  }
  func applyLink(_ job: GoalJob, _ result: LinkResponse) {
    guard performing(job), var copy = jobs.first(where: { $0.id == job.id }),
      let request = copy.current?.link
    else { return }
    var evidence = result.record
    if evidence.verdict == .verified && [.selection, .page].contains(request.action) {
      var bindings = [(Int, LinkRequest)]()
      do {
        for i in copy.steps.indices where i > copy.cursor {
          guard var r = copy.steps[i].link, r.inputFrom == request.action else { continue }
          guard let url = result.reference else {
            throw WorkspaceError.message("请在 Finder 中只选一个目标后重试。")
          }
          if request.action == .selection {
            try r.bind(url)
          } else {
            r.address = url.absoluteString
            _ = try r.url()
          }
          r.inputFrom = nil
          bindings.append((i, r))
        }
        for (i, r) in bindings { copy.steps[i].link = r }
        if !bindings.isEmpty { evidence.next = "已将核实后的目标交给后续工具，等待下一步确认。" }
      } catch { evidence = LinkReceipt(verdict: .pending, text: error.localizedDescription) }
    }
    copy.steps[copy.cursor].receipt = evidence
    var more = result.inserts
    if let revision = result.revision {
      copy.steps[copy.cursor].link = revision
      copy.steps[copy.cursor].attempted = false
      copy.state = .decision
      copy.detail = evidence.text + "\n" + evidence.next
    } else if [.failure, .pending].contains(evidence.verdict) {
      copy.state = .decision
      copy.detail = evidence.text + (evidence.next.isEmpty ? "" : "\n" + evidence.next)
    } else {
      if request.action == .selection, let proposed = more.first?.link,
        let i = copy.steps.indices.first(where: {
          $0 > copy.cursor && copy.steps[$0].link?.action == .git
        })
      {
        if copy.steps[i].link?.path == proposed.path { more = [] }
      }
      if request.action == .git, more.last?.op == .review,
        copy.steps.dropFirst(copy.cursor + 1).first?.op == .review
      {
        more.removeLast()
      }
      guard copy.steps.count + more.count <= 60 else {
        failed(job, "追加步骤后超过 60 步，请拆分任务。")
        return
      }
      copy.steps.insert(contentsOf: more, at: copy.cursor + 1)
      let description =
        evidence.verdict.rawValue + " · " + evidence.text
        + (evidence.next.isEmpty ? "" : "\n" + evidence.next)
      done(&copy, description)
    }
    write(copy)
  }
}
