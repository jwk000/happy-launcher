import AppKit

struct EngineOutput: Sendable {
  var values: EngineData
  var status = LinkVerdict.verified
  var note: String
  var revision: LinkRequest?
}
enum EngineRunner {
  static func script(
    _ plugin: EnginePlugin, input: EngineData, root: URL, token: ProcessCancellation
  ) async throws -> EngineOutput {
    try plugin.validate()
    try EngineJSON.check(input, plugin.inputs)
    guard let script = plugin.script else { throw WorkspaceError.message("缺少脚本。") }
    let fm = FileManager.default
    let dir = try TemporaryExchange.folder().appendingPathComponent("run-" + UUID().uuidString)
    try fm.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appendingPathComponent("input.json")
    try PrivateFile.write(EngineJSON.encode(input), to: file)
    let result = try await ProcessRunner.run(
      executable: "/bin/zsh", arguments: ["-f", "-c", script, "xiaole", file.path],
      directory: dir.path,
      environment: [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": dir.path, "TMPDIR": dir.path,
        "LANG": "en_US.UTF-8",
      ], inheritEnvironment: false, cancellation: token)
    guard !result.cancelled else { throw CancellationError() }
    guard result.exitCode == 0, !result.truncated, result.output.utf8.count <= 32768 else {
      throw WorkspaceError.message("脚本退出码 \(result.exitCode)，结果须在 32 KiB 内。")
    }
    guard let data = try? JSONDecoder().decode(EngineData.self, from: Data(result.output.utf8))
    else { throw WorkspaceError.message("脚本必须仅返回一个 JSON 对象，不能混入日志。") }
    try EngineJSON.check(data, plugin.outputs)
    return EngineOutput(values: data, note: "退出码 0 · 输出字段已校验")
  }

  @MainActor static func plugin(
    _ plugin: EnginePlugin, input: EngineData, root: URL, token: ProcessCancellation
  ) async throws -> EngineOutput {
    switch plugin.kind {
    case .rule:
      guard let rule = plugin.rule else { throw WorkspaceError.message("缺少规则。") }
      return EngineOutput(values: try rule.evaluate(input), note: "已计算规则 · " + rule.field)
    case .script: return try await script(plugin, input: input, root: root, token: token)
    case .app:
      guard let id = plugin.bundleID,
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
        Bundle(url: url)?.bundleIdentifier == id
      else { throw WorkspaceError.message("没有找到指定应用。") }
      let launched: NSRunningApplication
      if input.isEmpty {
        launched = try await NSWorkspace.shared.openApplication(
          at: url, configuration: NSWorkspace.OpenConfiguration())
      } else {
        let file = try TemporaryExchange.file(name: UUID().uuidString + ".json", bytes: EngineJSON.encode(input, pretty: true))
        launched = try await NSWorkspace.shared.open(
          [file], withApplicationAt: url, configuration: NSWorkspace.OpenConfiguration())
      }
      guard !launched.isTerminated, launched.bundleIdentifier == id else {
        throw WorkspaceError.message("未核实应用进程。")
      }
      return EngineOutput(
        values: ["bundle": .string(id), "pid": .integer(Int(launched.processIdentifier))],
        note: "已核对应用进程，应用内部处理结果需人工核实。")
    }
  }
  @MainActor static func run(
    _ g: EngineGrant, args: EngineData, model: LauncherModel, job: GoalJob, step: GoalStep,
    token: ProcessCancellation
  ) async throws -> EngineOutput {
    try Task.checkCancellation()
    try EngineJSON.check(args, g.tool.inputs)
    if g.revision != nil {
      let installed = try model.engine.library.resolve(g)
      return try await plugin(
        installed, input: args, root: model.goals.folder(job.id), token: token)
    }
    if let req = try g.target(args) {
      try req.validate(model.commands.commands)
      let result: LinkResponse
      switch req.action {
      case .inspect: result = try await Task.detached { try LinkLocal.inspect(req.resolve()) }.value
      case .git, .changes: result = try await LinkLocal.git(req, cancellation: token)
      case .command:
        guard !model.commands.isRunning else { throw WorkspaceError.message("已有命令正在运行。") }
        result = try await LinkLocal.command(
          req.command(model.commands.commands), cancellation: token)
      case .document: result = try await LinkFeishu.fetch(req, cancellation: token)
      case .book, .agenda:
        result = try await LinkSchedule.run(
          req, id: step.id, planner: model.planner,
          allowed: {
            !token.isCancelled
              && model.goals.jobs.contains {
                $0.id == job.id && $0.current?.id == step.id && $0.state == .running
              }
          })
      default: result = try await LinkDesktop.run(req, token: token, checkOnly: false)
      }
      var fields = result.fields
      fields["text"] = .string(result.record.text)
      switch req.action {
      case .page, .visit: fields["url"] = .string(result.reference?.absoluteString ?? "")
      case .selection: fields["path"] = .string(result.reference?.path ?? "")
      case .inspect: fields["path"] = .string(req.path)
      case .document: fields["titles"] = .strings(result.inserts.flatMap(\.tasks).map(\.title))
      default: break
      }
      return EngineOutput(
        values: fields, status: result.record.verdict, note: result.record.text,
        revision: result.revision)
    }
    let scoped=try job.engine?.project.map{try model.knowledge.project($0.id)}
    switch g.id {
    case "core.material":
      guard let prep=job.engine?.skill?.prep else {throw WorkspaceError.message("缺少材料步骤。")}
      return try await prep.execute(model,job:job,token:token)
    case "core.recap":
      let text=scoped.map{model.knowledge.recap($0)} ?? model.assistant.summary("今天",recap:true)
      return .init(values:["text":.string(text)],note:"已整理今日工作回顾。")
    case "core.focus":
      let minutes=job.engine?.skill?.minutes ?? 25
      guard model.planner.book.focus==nil else {throw WorkspaceError.message("已有专注或休息计时。")}
      model.planner.beginFocus(minutes:minutes)
      guard model.planner.book.focus?.duration==minutes*60 else {throw WorkspaceError.message("未能启动专注。")}
      return .init(values:["minutes":.integer(minutes)],note:"已启动专注计时。")
    case "core.today":
      let scope=scoped.map{Set(model.knowledge.tasks($0).map(\.id))}
      let tasks = model.planner.today(Date()).filter { !$0.done && !$0.event && (scope?.contains($0.id) ?? true) }
      return EngineOutput(
        values: [
          "count": .integer(tasks.count), "titles": .strings(tasks.prefix(20).map(\.title)),
        ], note: "今天有 \(tasks.count) 项待办")
    case "core.brief":
      guard case .integer(let count) = args["count"], case .strings(let titles) = args["titles"]
      else { throw WorkspaceError.message("需要数量和标题列表。") }
      let value = (["今日待办 · \(count) 项"] + titles.map { "○ " + $0 }).joined(separator: "\n")
      return EngineOutput(
        values: ["text": .string(value), "hasTasks": .boolean(count > 0)],
        note: "已整理 \(titles.count) 个标题")
    case "core.todo":
      guard case .string(let title) = args["title"], !title.leTrim.isEmpty, title.count <= 300
      else { throw WorkspaceError.message("需要 1–300 字待办标题。") }
      if model.planner.item(step.key) == nil {
        guard model.planner.save(.init(id: step.key, title: title)) else {
          throw WorkspaceError.message(model.planner.notice)
        }
      }
      guard model.planner.item(step.key)?.title == title.leTrim else {
        throw WorkspaceError.message("待办已经变化，请核实。")
      }
      return EngineOutput(values: ["taskID": .string(step.key)], note: "已回读待办 · " + title)
    case "core.note":
      guard case .string(let text) = args["text"], !text.leTrim.isEmpty, !model.store.isReadOnly
      else { throw WorkspaceError.message("需要非空正文和可写的便签。") }
      if !model.store.data.notes.contains(where: { $0.id == step.key }) {
        model.store.update {
          $0.notes.insert(.init(id: step.key, title: String(text.prefix(36)), text: text), at: 0)
        }
      }
      guard model.store.flush(),
        model.store.data.notes.contains(where: { $0.id == step.key && $0.text == text })
      else { throw WorkspaceError.message("请核实便签保存结果。") }
      return EngineOutput(values: ["noteID": .string(step.key)], note: "已保存并核对便签")
    case "core.handoff":
      guard case .string(let text) = args["text"], !text.leTrim.isEmpty, !model.handoff.busy else {
        throw WorkspaceError.message("请检查文字和接力盘状态。")
      }
      var item = HandoffItem(.text(text), "小乐智能执行")
      item.id = step.id
      if !model.handoff.items.contains(where: { $0.id == item.id }) {
        try model.handoff.insert([item])
      }
      return EngineOutput(values: ["itemID": .string(step.key)], note: "已加入接力盘")
    default: throw WorkspaceError.message("未知工具。")
    }
  }
}
