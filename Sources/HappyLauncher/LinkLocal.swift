import AppKit

enum LinkLocal {
  static func inspect(_ url: URL) throws -> LinkResponse {
    let attrs = try url.resourceValues(forKeys: [
      .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
    ])
    var lines = [url.path]
    if attrs.isDirectory == true {
      let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
      lines += ["目录 · \(names.count) 项", names.prefix(15).joined(separator: "、")]
    } else {
      lines.append("文件 · \(attrs.fileSize ?? 0) 字节")
    }
    if let d = attrs.contentModificationDate { lines.append("修改于 " + d.formatted()) }
    return LinkResponse(.verified, lines.joined(separator: "\n"))
  }
  static func git(_ req: LinkRequest, cancellation: ProcessCancellation) async throws
    -> LinkResponse
  {
    let dir = try req.resolve()
    let path = dir.path
    let root = try await GitClient.checked(
      ["rev-parse", "--show-toplevel"], path: path, cancellation: cancellation
    ).trimmingCharacters(in: .newlines)
    guard URL(fileURLWithPath: root).resolvingSymlinksInPath().path == path else {
      throw WorkspaceError.message("请选择仓库根目录，当前路径属于上层仓库。")
    }
    let status = try await GitClient.status(path, cancellation: cancellation)
    let info = [
      dir.lastPathComponent, status.summary, "HEAD " + String(status.head.prefix(12)),
      status.upstream.isEmpty ? "未配置上游" : "上游 " + status.upstream + "（本机引用）",
    ].joined(separator: "\n")
    let fields:EngineData = ["branch":.string(status.branch),"changed":.integer(status.changed),"conflicts":.integer(status.conflicts),"head":.string(status.head)]
    func structured(_ response:LinkResponse) -> LinkResponse {
      var value = response
      value.fields = fields
      return value
    }
    if req.action == .changes {
      let text = try await GitClient.checked(
        ["status", "--porcelain=v1", "-z", "--untracked-files=normal"], path: path,
        cancellation: cancellation)
      let parts = text.split(separator: "\0")
      var rows = [String]()
      var i = 0
      while i < parts.count && rows.count < 60 {
        let line = String(parts[i])
        i += 1
        let code = line.prefix(2)
        if (code.contains("R") || code.contains("C")) && i < parts.count {
          rows.append(String(code) + " " + String(parts[i]) + " → " + String(line.dropFirst(3)))
          i += 1
        } else {
          rows.append(line)
        }
      }
      return structured(LinkResponse(
        .verified,
        info + "\n" + (rows.isEmpty ? "工作树干净" : rows.joined(separator: "\n"))
          + (i < parts.count ? "\n仅展示前 60 项" : "")))
    }
    var flags = [String]()
    if let op = status.operation { flags.append("存在未结束的 \(op)") }
    if status.conflicts > 0 { flags.append("\(status.conflicts) 项冲突") }
    if status.changed > 0 { flags.append("\(status.changed) 项本地变更") }
    if status.detached { flags.append("处于游离 HEAD") }
    if status.behind > 0 { flags.append("本地已知上游领先 \(status.behind) 个提交") }
    if flags.isEmpty { return structured(LinkResponse(.verified, info + "\n工作树干净", next: "无需补查文件清单，继续原计划。")) }
    var steps = [GoalStep]()
    if status.changed > 0 {
      var listing = req
      listing.action = .changes
      listing.derived = true
      steps.append(listing.step)
    }
    steps.append(GoalStep(.review, "核对仓库状态，确认后才继续后续操作"))
    return structured(LinkResponse(
      .attention, info + "\n" + flags.joined(separator: " · "),
      next: steps.count > 1 ? "已追加变更清单与人工复核。" : "已插入仓库复核。", steps: steps))
  }
  static func command(_ command: LauncherCommand, cancellation: ProcessCancellation) async throws
    -> LinkResponse
  {
    guard LinkRequest.eligible(command) else {
      throw WorkspaceError.message("只支持无参数、无自定义环境的已登记脚本。")
    }
    let result = try await ShellRunner.run(command: command, cancellation: cancellation)
    if result.cancelled { throw CancellationError() }
    let evidence =
      "\(command.name) · 退出码 \(result.exitCode)" + (result.truncated ? " · 日志超限" : "")
      + "\n日志 \(result.output.utf8.count) 字节，正文不写入任务。"
    return LinkResponse(
      result.exitCode == 0 ? .verified : .failure, evidence,
      next: result.exitCode == 0 ? "进程正常退出，具体业务结果仍需复核。" : "已停止后续步骤，检查后可重试。")
  }
}

enum LinkFeishu {
  static var binary: String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return [
      home + "/.local/bin/feishu-operator", "/opt/homebrew/bin/feishu-operator",
      "/usr/local/bin/feishu-operator",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }
  }
  static func data(_ result: CommandResult) throws -> [String: Any] {
    guard result.exitCode == 0, !result.truncated, !result.cancelled,
      let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8))
        as? [String: Any],
      object["ok"] as? Bool == true, let data = object["data"] as? [String: Any]
    else {
      throw WorkspaceError.message("无法读取飞书文档，请检查 feishu-operator 登录、文档权限和内容大小，完成授权后重试。")
    }
    return data
  }
  static func read(_ url: URL, run: @Sendable ([String]) async throws -> CommandResult) async throws
    -> LinkResponse
  {
    var token = url.lastPathComponent
    var title = "飞书文档"
    if url.path.hasPrefix("/wiki/") {
      let node = try data(
        await run([
          "document", "get-wiki-node", "--url", "https://" + (url.host ?? "") + url.path,
          "--format", "json",
        ]))
      guard node["obj_type"] as? String == "docx", let value = node["obj_token"] as? String,
        !value.leMatch(#"^[a-zA-Z0-9]+$"#).isEmpty
      else { throw WorkspaceError.message("此 Wiki 节点未指向可读取的新版文档。") }
      token = value
      title = (node["title"] as? String) ?? title
    }
    try Task.checkCancellation()
    let body = try data(
      await run(["document", "get-content", "--document-id", token, "--format", "json"]))
    guard body["document_id"] as? String == token, let text = body["content"] as? String else {
      throw WorkspaceError.message("文档标识或正文未能核实。")
    }
    let candidates = (try? LeExtraction.candidates([.init(.text(text), title)])) ?? []
    let summary =
      String(title.prefix(120)) + " · \(text.count) 字 · \(candidates.count) 条候选\n"
      + String(text.prefix(320))
    if candidates.isEmpty {
      var result = LinkResponse(.verified, summary, next: "没有发现明确清单，不创建待办。")
      result.documentBody = text
      return result
    }
    var create = GoalStep(.tasks, "飞书行动项")
    create.tasks = candidates.map { PlanItem(title: $0.title) }
    var result = LinkResponse(
      .attention, summary, next: "已加入待办核对和进度跟踪。", steps: [create, GoalStep(.wait)])
    result.documentBody = text
    return result
  }
  static func fetch(_ request: LinkRequest, cancellation: ProcessCancellation) async throws
    -> LinkResponse
  {
    guard let path = binary else {
      throw WorkspaceError.message("本机未安装 feishu-operator，需要安装并登录后才可读取。")
    }
    return try await read(request.url()) { args in
      try await ProcessRunner.run(
        executable: path, arguments: args,
        directory: FileManager.default.homeDirectoryForCurrentUser.path,
        environment: ["FEISHU_OPERATOR_NO_BROWSER": "1"], cancellation: cancellation)
    }
  }
}
