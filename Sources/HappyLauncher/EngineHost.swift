import AppKit
import Combine

@MainActor
final class EngineHost: ObservableObject {
  unowned let model: LauncherModel
  let library: PluginLibrary
  @Published private(set) var busy: UUID?
  private var grants = Set<UUID>()
  private var worker: Task<Void, Never>?
  private var token: ProcessCancellation?
  var transport: @Sendable (EnginePrompt) async throws -> EngineChoice = EnginePrompt.send
  var hub: GoalCenter { model.goals }
  init(_ model: LauncherModel) {
    self.model = model
    library = PluginLibrary(directory: model.dataDirectory)
    library.changed = { [weak self] in self?.invalidate() }
  }
  var catalog: [EngineGrant] {
    EngineTool.core.map(EngineGrant.init) + LinkAction.allCases.map(EngineGrant.init)
      + library.tools.filter(\.enabled).map(EngineGrant.init)
  }
  func validate(_ run: EngineRun) throws {
    try run.validate()
    if let binding=run.project {
        guard binding.workspace==hub.space,run.skill != nil else {throw WorkspaceError.message("项目工作空间已切换。")}
        _=try model.knowledge.project(binding.id)
    }
    if let recipe=run.skill {
        let expected=try recipe.grants(catalog)
        guard run.model==nil,!run.share,expected.map(\.tool)==run.grants.map(\.tool),expected.map(\.condition)==run.grants.map(\.condition),
              expected.map({$0.link?.inputFrom})==run.grants.map({$0.link?.inputFrom}) else {throw WorkspaceError.message("技能步骤已变化，请重新授权。")}
        try EngineJSON.check(run.seed,recipe.inputs(expected))
    }
    if let id = run.model {
      guard !id.isEmpty, id == model.memory.archive.modelID else {
        throw WorkspaceError.message("模型已变更或停用，请重新授权。")
      }
    }
    for g in run.grants {
      if g.revision != nil {
        let p = try library.resolve(g)
        try p.validate()
        guard g.tool == catalog.first(where: { $0.id == g.id })?.tool else {
          throw WorkspaceError.message("插件声明已变化。")
        }
      } else if let req = g.link {
        var expected = EngineGrant(req.action)
        expected.useResult(req.inputFrom != nil)
        guard expected.tool == g.tool, expected.link?.inputFrom == req.inputFrom else {
          throw WorkspaceError.message("工具声明不匹配。")
        }
        if req.inputFrom == nil && !run.status.contains(where: { $0.choice.tool == g.id }) {
          try req.validate(model.commands.commands)
        }
      } else if !EngineTool.core.contains(g.tool) && run.skill?.extras.contains(g.tool) != true {
        throw WorkspaceError.message("未注册的内置工具。")
      }
    }
  }
  func start(_ title: String, run: EngineRun) throws {
    guard !title.leTrim.isEmpty, title.count <= 1200, run.pending == nil, run.final == nil,
      run.answer == nil, run.question == nil, run.status.isEmpty, run.calls == 0
    else { throw WorkspaceError.message("请填写新目标，最多 1200 字。") }
    try validate(run)
    if let prep=run.skill?.prep,try prep.snapshot(model.handoff.selection) != run.materialFingerprint {throw WorkspaceError.message("接力盘选择已变，请重新核对。")}
    if run.model != nil { _ = try EnginePrompt(goal: title, run: run) }
    let job = GoalJob(
      workspace: hub.space, title: title.leTrim, steps: [GoalStep(.intelligent, "选择下一步")],
      engine: run)
    guard model.store.flush(), hub.write(job) else { throw WorkspaceError.message("未能保存执行任务。") }
    grants.insert(job.id)
    model.assistant.goalMode = true
    hub.select(job.id)
  }
  func invalidate() {
    for job in hub.active {
      guard job.current?.op == .intelligent, let run = job.engine,
        run.grants.contains(where: { $0.revision != nil && (try? library.resolve($0)) == nil })
      else { continue }
      revoke(job.id)
    }
  }
  func stop(_ id: UUID) {
    if busy == id {
      token?.cancel()
      worker?.cancel()
    }
  }
  func stopAll() {
    if let id = busy { stop(id) }
    grants.removeAll()
  }
  func revoke(_ id: UUID) {
    guard var job = hub.active.first(where: { $0.id == id }), job.engine != nil else { return }
    grants.remove(id)
    stop(id)
    job.engine?.revoked = true
    job.state = .blocked
    job.detail = "本次授权已撤销或插件已变化，已停止。可取消此任务后重新创建。"
    hub.write(job)
  }
  func authorized(_ id: UUID) -> Bool { grants.contains(id) }
  func reauthorize(_ id: UUID) {
    guard var job = hub.active.first(where: { $0.id == id }), let run = job.engine, !run.revoked,
      busy != id
    else { return }
    do {
      try validate(run)
      grants.insert(id)
      if job.state == .blocked || job.state == .paused {
        job.state = .running
        job.detail = ""
        hub.write(job)
      }
      objectWillChange.send()
    } catch { hub.linkError(error.localizedDescription) }
  }
  func schedule(_ job: GoalJob) {
    guard busy == nil, job.state == .running, job.engine != nil else { return }
    guard authorized(job.id) else {
      block(job, "已恢复执行记录。请重新核对本次授权。")
      return
    }
    startWork(job, approved: false)
  }
  func accept(_ id: UUID, stepID: UUID) {
    guard let job = hub.active.first(where: { $0.id == id }), job.current?.id == stepID,
      job.state == .decision, job.engine != nil,
      authorized(id), busy == nil
    else { return }
    startWork(job, approved: true)
  }
  private func startWork(_ job: GoalJob, approved: Bool) {
    busy = job.id
    let process = ProcessCancellation()
    token = process
    worker = Task {
      defer {
        self.worker = nil
        self.token = nil
        self.busy = nil
      }
      do { try await self.advance(job, approved: approved, token: process) } catch {
        guard !Task.isCancelled else { return }
        let reason = (error as? WorkspaceError)?.localizedDescription ?? "调用失败，请核实目标、输入和网络状态。"
        self.block(job, reason)
      }
    }
  }
  func wait() async { await worker?.value }
  private func live(_ job: GoalJob) -> Bool {
    hub.active.contains {
      $0.id == job.id && $0.current?.id == job.current?.id
        && ($0.state == .running || $0.state == .decision)
    }
  }
  private func block(_ job: GoalJob, _ reason: String) {
    guard live(job), var current = hub.jobs.first(where: { $0.id == job.id }) else { return }
    current.state = .blocked
    current.detail = reason
    hub.write(current)
  }
  private func check(_ job: GoalJob) throws {
    try Task.checkCancellation()
    guard live(job), authorized(job.id), let run = job.engine else { throw CancellationError() }
    try validate(run)
  }
  private func advance(_ job: GoalJob, approved: Bool, token: ProcessCancellation) async throws {
    guard var run = job.engine, let step = job.current else { return }
    try check(job)
    var copy = job
    if step.attempted && !approved {
      copy.state = .decision
      copy.detail = "上次请求的结果未完整记录。请核实是否已经执行，避免重复调用或计费。"
      hub.write(copy)
      return
    }
    if run.pending == nil {
      if run.calls >= run.limit
        || !run.grants.contains(where: { run.allowed($0) }) && run.model == nil
      {
        finish(job, reason: run.calls >= run.limit ? "已到本次调用上限，停止并保留结果。" : "已执行所有可用步骤。")
        return
      }
      let choice: EngineChoice
      if run.model != nil {
        let prompt = try EnginePrompt(goal: job.title, run: run)
        copy.state = .running
        copy.detail = "正在请求模型选择下一步…"
        copy.steps[copy.cursor].attempted = true
        run.calls += 1
        copy.engine = run
        guard hub.write(copy) else { return }
        choice = try await transport(prompt)
        try check(copy)
        guard prompt.options.contains(choice.tool) else {
          throw WorkspaceError.message("模型选择的工具不在本轮授权范围，执行已停止。")
        }
      } else {
        choice = run.localChoice()
        run.calls += 1
      }
      if choice.tool == "finish" || choice.tool == "ask" {
        copy.engine = run
        copy.steps[copy.cursor].attempted = false
        if choice.tool == "ask" {
          copy.state = .decision
          copy.detail = choice.reason
          copy.engine?.pending = choice
          hub.write(copy)
        } else {
          finish(copy, reason: choice.reason)
        }
        return
      }
      let (grant, _) = try run.resolve(choice)
      run.pending = choice
      copy.engine = run
      copy.steps[copy.cursor].title = grant.tool.name
      copy.steps[copy.cursor].attempted = false
      copy.detail = choice.reason
      if grant.tool.confirmation {
        copy.state = .decision
        hub.write(copy)
        return
      }
    }
    guard let choice = run.pending else { return }
    if choice.tool == "ask" {
      copy.state = .decision
      copy.detail = choice.reason
      hub.write(copy)
      return
    }
    let (g, input) = try run.resolve(choice)
    if g.tool.confirmation && !approved {
      copy.state = .decision
      copy.detail = choice.reason
      hub.write(copy)
      return
    }
    try check(copy)
    copy.steps[copy.cursor].attempted = true
    copy.state = .running
    copy.detail = "执行中 · " + g.tool.name
    guard hub.write(copy) else { return }
    let deadline = Task {
      try? await Task.sleep(for: .seconds(g.revision == nil ? 90 : 30))
      if !Task.isCancelled { token.cancel() }
    }
    defer { deadline.cancel() }
    do {
      let output = try await EngineRunner.run(
        g, args: input, model: model, job: copy, step: step, token: token)
      try check(copy)
      guard !token.isCancelled else { throw WorkspaceError.message("工具已超时，请核实实际结果。") }
      if let revision = output.revision, let i = run.grants.firstIndex(where: { $0.id == g.id }) {
        run.grants[i].link = revision
        copy.engine = run
        copy.steps[copy.cursor].attempted = false
        copy.state = .decision
        copy.detail = output.note + " · 尚未写入，请核对新的时间与目标日历。"
        hub.write(copy)
        return
      }
      if output.status == .verified || output.status == .attention {
        try EngineJSON.check(output.values, g.tool.outputs)
      }
      record(copy, choice: choice, output: output)
    } catch {
      try check(copy)
      let message = (error as? WorkspaceError)?.localizedDescription ?? "工具未返回有效结果，请在应用中核对。"
      record(copy, choice: choice, output: .init(values: [:], status: .failure, note: message))
    }
  }
  func answer(_ id: UUID, stepID: UUID, text: String) {
    guard var job = hub.active.first(where: { $0.id == id }), job.current?.id == stepID,
      job.engine?.pending?.tool == "ask", job.state == .decision,
      authorized(id), !text.leTrim.isEmpty, text.count <= 500
    else { return }
    let question = job.engine?.pending?.reason
    job.engine?.question = question
    job.engine?.pending = nil
    job.engine?.answer = text
    job.state = .running
    job.detail = "已收到补充，继续规划。"
    hub.write(job)
    hub.comments = ""
  }
  func skip(_ id: UUID, stepID: UUID) {
    guard authorized(id), let job = hub.active.first(where: { $0.id == id }),
      job.current?.id == stepID, let choice = job.engine?.pending, job.state == .decision,
      busy != id
    else { return }
    record(job, choice: choice, output: .init(values: [:], status: .failure, note: "用户跳过本次调用。"))
  }
  private func record(_ job: GoalJob, choice: EngineChoice, output: EngineOutput) {
    guard live(job), var run = job.engine else { return }
    var copy = job
    let ok = [.verified, .attention].contains(output.status)
    let evidence = String(output.note.prefix(1400))
    run.status.append(
      .init(choice: choice, status: output.status, values: ok ? output.values : [:], note: evidence)
    )
    run.pending = nil
    copy.engine = run
    copy.steps[copy.cursor].output = choice.reason + "\n" + evidence
    copy.steps[copy.cursor].receipt = LinkReceipt(verdict: output.status, text: evidence)
    copy.steps[copy.cursor].ended = Date()
    copy.cursor += 1
    copy.steps.append(.init(.intelligent, "选择下一步"))
    copy.detail = ok ? "已收到结果，正在调整下一步。" : "未取得有效结果，该工具不再自动重试。"
    copy.state = .running
    hub.write(copy)
  }
  private func finish(_ job: GoalJob, reason: String) {
    guard live(job), let run = job.engine else { return }
    var copy = job
    let unresolved =
      run.status.contains { ![.verified, .attention].contains($0.status) } || run.status.isEmpty
      || (run.calls >= run.limit
        && (run.model != nil || run.grants.contains(where: { run.allowed($0) })))
      || (run.model == nil && run.grants.contains(where: { run.allowed($0) }))
    copy.engine?.final = reason
    copy.steps[copy.cursor].title = "执行总结"
    copy.steps[copy.cursor].output = reason
    copy.steps[copy.cursor].ended = Date()
    copy.cursor += 1
    if unresolved {
      copy.steps.append(.init(.review, "有未核实结果，请核对后结束"))
      copy.state = .decision
      copy.detail = reason
    } else {
      copy.state = .finished
      copy.detail = ""
    }
    hub.write(copy)
    grants.remove(job.id)
  }
}
