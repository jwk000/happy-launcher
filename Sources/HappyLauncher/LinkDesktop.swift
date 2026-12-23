import AppKit
import ApplicationServices

enum LinkDesktop {
  enum Query: CaseIterable, Sendable {
    case finder, chrome, safari, terminal
    var source: String {
      switch self {
      case .finder:
        return """
          tell application id "com.apple.finder"
              set paths to {}
              repeat with anItem in (selection as alias list)
                  set end of paths to (POSIX path of anItem)
                  if (count of paths) > 50 then exit repeat
              end repeat
              set AppleScript's text item delimiters to (ASCII character 30)
              return paths as text
          end tell
          """
      case .safari:
        return """
          tell application id "com.apple.Safari"
              if (count of documents) = 0 then return ""
              return (URL of front document) & linefeed & (name of front document)
          end tell
          """
      case .chrome:
        return """
          tell application id "com.google.Chrome"
              if (count of windows) = 0 then return ""
              set currentTab to active tab of front window
              return (URL of currentTab) & linefeed & (title of currentTab)
          end tell
          """
      case .terminal:
        return """
          tell application id "com.apple.Terminal"
              if (count of windows) = 0 then return ""
              set currentTab to selected tab of front window
              return (tty of currentTab) & linefeed & ((busy of currentTab) as text)
          end tell
          """
      }
    }
    func value(_ token: ProcessCancellation) async throws -> String {
      let result = try await ProcessRunner.run(
        executable: "/usr/bin/osascript", arguments: ["-e", source], cancellation: token)
      guard !result.cancelled else { throw CancellationError() }
      guard result.exitCode == 0, !result.truncated else {
        throw WorkspaceError.message("未能读取应用状态，请检查应用窗口以及系统设置 → 隐私与安全性 → 自动化。")
      }
      return result.output.hasSuffix("\n") ? String(result.output.dropLast()) : result.output
    }
  }
  static func webResult(_ raw: String, expected: URL?) throws -> LinkResponse {
    let pair = raw.split(separator: "\n", maxSplits: 1)
    guard let first = pair.first, let url = URL(string: String(first)), let host = url.host,
      ["http", "https"].contains(url.scheme)
    else {
      return LinkResponse(.pending, "未读到活动网页，请检查浏览器前台标签。")
    }
    let title = pair.count > 1 ? String(pair[1].prefix(140)) : "网页"
    let publicURL = host + String(url.path.prefix(220))
    if let expected {
      func key(_ value: URL) -> String {
        guard var c = URLComponents(url: value, resolvingAgainstBaseURL: false) else {
          return value.absoluteString
        }
        c.host = c.host?.lowercased()
        if c.path.isEmpty { c.path = "/" }
        return c.string ?? value.absoluteString
      }
      guard key(url) == key(expected) else {
        return LinkResponse(.pending, "当前页与目标地址不同，可能发生跳转或切换标签。\n" + publicURL)
      }
    }
    var result = LinkResponse(
      .verified, title + "\n" + publicURL,
      next: expected == nil ? "当前标签地址已读取。" : "活动标签地址与目标一致，不代表网页内容已加载成功。")
    var clean = URLComponents(url: url, resolvingAgainstBaseURL: false)
    clean?.query = nil
    clean?.fragment = nil
    clean?.user = nil
    clean?.password = nil
    result.reference = clean?.url
    return result
  }
  static func terminalDirectory(_ device: String, token: ProcessCancellation) async throws
    -> String?
  {
    guard !device.leMatch(#"^/dev/ttys[0-9]+$"#).isEmpty else { return nil }
    let list = try await ProcessRunner.run(
      executable: "/bin/ps", arguments: ["-t", String(device.dropFirst(5)), "-o", "pid=,comm="],
      cancellation: token)
    for line in list.output.split(separator: "\n") {
      let parts = line.split(whereSeparator: \.isWhitespace)
      guard parts.count >= 2, let pid = Int(parts[0]), pid > 0,
        ["zsh", "bash", "fish", "sh"].contains(
          URL(fileURLWithPath: String(parts[1])).lastPathComponent.trimmingCharacters(
            in: CharacterSet(charactersIn: "-")))
      else { continue }
      let result = try await ProcessRunner.run(
        executable: "/usr/sbin/lsof", arguments: ["-a", "-p", String(pid), "-d", "cwd", "-Fn"],
        cancellation: token)
      if result.exitCode == 0,
        let cwd = result.output.split(separator: "\n").first(where: { $0.hasPrefix("n/") })
      {
        return String(cwd.dropFirst())
      }
    }
    return nil
  }
  struct Window: Sendable {
    var title: String
    var document: String?
  }
  static func windows(_ pid: pid_t) -> [Window]? {
    guard AXIsProcessTrusted() else { return nil }
    let target = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(target, 0.5)
    var value: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(target, kAXWindowsAttribute as CFString, &value) == .success,
      let list = value as? [AXUIElement]
    else { return nil }
    return list.prefix(15).map { item in
      AXUIElementSetMessagingTimeout(item, 0.25)
      func string(_ key: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, key as CFString, &v) == .success else {
          return nil
        }
        return v as? String
      }
      return Window(
        title: string(kAXTitleAttribute) ?? "未命名窗口", document: string(kAXDocumentAttribute))
    }
  }
  static func codeResult(_ windows: [Window]?, target: URL?) -> LinkResponse {
    guard let windows else {
      return LinkResponse(.pending, "VS Code 进程已找到，请在「隐私与安全性 → 辅助功能」授权后重新检查窗口。")
    }
    if let target {
      if windows.contains(where: { window in
        guard let raw = window.document else { return false }
        let u = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(string: raw)
        return u?.isFileURL == true
          && u?.resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path
      }) {
        return LinkResponse(.verified, "VS Code 文档路径匹配 · " + target.lastPathComponent)
      }
      return LinkResponse(.pending, "已请求打开，窗口未提供匹配的完整文档路径。请核实文件或工程。")
    }
    return LinkResponse(
      .verified,
      "VS Code · 可见窗口 \(windows.count)\n"
        + windows.map { String($0.title.prefix(150)) }.joined(separator: "\n"))
  }
  @MainActor static func run(_ req: LinkRequest, token: ProcessCancellation, checkOnly: Bool)
    async throws -> LinkResponse
  {
    let workspace = NSWorkspace.shared
    func app(_ id: String) throws -> URL {
      guard let url = workspace.urlForApplication(withBundleIdentifier: id) else {
        throw WorkspaceError.message("未安装或未找到 " + id)
      }
      return url
    }
    func running(_ id: String) -> NSRunningApplication? {
      NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
        !$0.isTerminated
      })
    }
    func open(_ u: URL, _ id: String) async throws {
      _ = try await workspace.open(
        [u], withApplicationAt: app(id), configuration: NSWorkspace.OpenConfiguration())
      try await Task.sleep(for: .milliseconds(750))
    }
    switch req.action {
    case .selection, .reveal:
      let target = req.action == .reveal ? try req.resolve() : nil
      if let target, !checkOnly {
        workspace.activateFileViewerSelecting([target])
        try await Task.sleep(for: .milliseconds(500))
      }
      let paths = try await Query.finder.value(token).split(separator: "\u{1e}").map {
        URL(fileURLWithPath: String($0))
      }
      if let target {
        return paths.contains(where: { $0.standardizedFileURL.path == target.path })
          ? LinkResponse(.verified, "Finder 选中路径一致 · " + target.lastPathComponent)
          : LinkResponse(.pending, "未找到预期的 Finder 选中项。")
      }
      guard !paths.isEmpty else { return LinkResponse(.pending, "Finder 还没有选中项，请选好后重新读取。") }
      var summary = "Finder · " + (paths.count > 50 ? "前 50 项" : "已选 \(paths.count) 项")
      var more = [GoalStep]()
      for u in paths.prefix(50) {
        let kind = try? FileKind.read(u)
        summary += "\n" + (kind?.rawValue ?? "不可读") + " · " + u.lastPathComponent
      }
      if paths.count == 1,
        FileManager.default.fileExists(atPath: paths[0].appendingPathComponent(".git").path)
      {
        var r = LinkRequest(.git)
        try r.bind(paths[0])
        more.append(r.step)
      }
      var result = LinkResponse(
        .verified, summary, next: more.isEmpty ? "" : "发现仓库，已建议检查 Git 状态，等待确认。", steps: more)
      if paths.count == 1 { result.reference = paths.first }
      return result
    case .page, .visit:
      let expected = req.action == .visit ? try req.url() : nil
      if let expected, !checkOnly { try await open(expected, req.browser.bundle) }
      guard running(req.browser.bundle) != nil else {
        return LinkResponse(.pending, "请先打开 " + req.browser.rawValue + " 窗口。")
      }
      let raw = try await (req.browser == .safari ? Query.safari : .chrome).value(token)
      return try webResult(raw, expected: expected)
    case .codeState, .codeOpen:
      let id = "com.microsoft.VSCode"
      let target = req.action == .codeOpen ? try req.resolve() : nil
      if let target, !checkOnly { try await open(target, id) }
      guard let pid = running(id)?.processIdentifier else {
        return LinkResponse(.pending, "VS Code 尚未运行。")
      }
      let list = await Task.detached { windows(pid) }.value
      return codeResult(list, target: target)
    case .lark:
      let id = "com.electron.lark"
      if !checkOnly {
        _ = try await workspace.openApplication(
          at: app(id), configuration: NSWorkspace.OpenConfiguration())
        try await Task.sleep(for: .milliseconds(700))
      }
      guard let pid = running(id)?.processIdentifier else {
        return LinkResponse(.pending, "未确认飞书进程。")
      }
      let count = await Task.detached { windows(pid)?.count }.value
      guard let count, count > 0 else { return LinkResponse(.pending, "飞书进程已运行，未核实窗口。请检查辅助功能权限。") }
      return LinkResponse(.verified, "飞书已运行 · \(count) 个窗口，未读取聊天内容。")
    case .terminal, .directory:
      let id = "com.apple.Terminal"
      let target = req.action == .directory ? try req.resolve() : nil
      if let target, !checkOnly { try await open(target, id) }
      guard running(id) != nil else { return LinkResponse(.pending, "终端尚未运行。") }
      let pair = try await Query.terminal.value(token).split(separator: "\n")
      guard pair.count == 2 else { return LinkResponse(.pending, "未读到终端窗口。") }
      let device = String(pair[0])
      let brief = device + (pair[1] == "true" ? " · 正忙" : " · 空闲")
      if let target {
        let cwd = try await terminalDirectory(device, token: token)
        guard cwd == target.path else { return LinkResponse(.pending, brief + " · 未能核实终端目录。") }
        return LinkResponse(.verified, brief + " · 目录一致 " + target.lastPathComponent)
      }
      return LinkResponse(.verified, brief)
    default: throw WorkspaceError.message("不支持的桌面操作。")
    }
  }
}
