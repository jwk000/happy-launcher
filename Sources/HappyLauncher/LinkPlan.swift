import AppKit
import CryptoKit

enum LinkFamily: String, CaseIterable, Codable, Sendable {
  case finder = "Finder"
  case browser = "浏览器"
  case code = "VS Code"
  case git = "Git"
  case shell = "终端"
  case lark = "飞书"
  case calendar = "日历"
  var icon: String {
    switch self {
    case .finder: "folder.fill"
    case .browser: "globe"
    case .code: "chevron.left.forwardslash.chevron.right"
    case .git: "arrow.triangle.branch"
    case .shell: "terminal"
    case .lark: "paperplane.fill"
    case .calendar: "calendar"
    }
  }
  var tools: [LinkAction] { LinkAction.allCases.filter { $0.family == self } }
}
enum LinkAction: String, Codable, CaseIterable, Sendable {
  case selection = "读取 Finder 选中项"
  case inspect = "检查文件或目录"
  case reveal = "在 Finder 中定位"
  case page = "读取当前网页"
  case visit = "打开并核对网页"
  case codeState = "查看编辑器窗口"
  case codeOpen = "打开文件或工程"
  case git = "检查仓库状态"
  case changes = "读取变更清单"
  case terminal = "查看终端状态"
  case directory = "打开终端目录"
  case command = "运行已登记命令"
  case document = "读取文档与行动项"
  case lark = "打开飞书并检查窗口"
  case agenda = "查询系统日历"
  case book = "检查空闲并创建日程"
  var family: LinkFamily {
    switch self {
    case .selection, .inspect, .reveal: .finder
    case .page, .visit: .browser
    case .codeState, .codeOpen: .code
    case .git, .changes: .git
    case .terminal, .directory, .command: .shell
    case .document, .lark: .lark
    case .agenda, .book: .calendar
    }
  }
  var explanation: String {
    switch self {
    case .selection: "通过自动化读取选中文件的路径与类型，任务记录显示名称。"
    case .inspect: "检查本机路径、类型、大小和修改时间，目录只枚举第一层。"
    case .reveal: "在 Finder 中定位，再读取选中项核对路径。"
    case .page: "通过自动化读取活动标签页。结果保留标题、域名和路径，省略查询参数。"
    case .visit: "请求指定浏览器打开网址，再核对前台标签地址。"
    case .codeState: "通过辅助功能读取 VS Code 窗口标题和当前文档名称。"
    case .codeOpen: "用 VS Code 打开指定目标，通过窗口的文档路径验证。"
    case .git: "读取分支、HEAD、上游和改动。发现改动后自动补查文件清单。"
    case .changes: "读取工作树、暂存区和未跟踪文件的名称，不读取改动正文。"
    case .terminal: "通过自动化读取终端前台标签的忙闲状态和设备号，不读取历史内容。"
    case .directory: "用终端打开目录，再核对新标签的 Shell 工作目录。"
    case .command: "仅运行手动选定的无参数脚本，按退出码验证。脚本可修改文件或访问网络。"
    case .document: "通过本机 feishu-operator 读取指定文档或 Wiki。仅保留摘要和候选事项，不发送消息。"
    case .lark: "打开本机飞书，核对进程和窗口，不读取聊天内容。"
    case .agenda: "读取所选日期的系统日历，提取事件时间与标题，查找空闲时段。"
    case .book: "核对所有可见日历。冲突时建议新时段，空闲时写入系统默认日历并回读。"
    }
  }
  var needsFile: Bool { [.inspect, .reveal, .git, .changes, .codeOpen, .directory].contains(self) }
  var folderOnly: Bool { [.git, .changes, .directory].contains(self) }
  var alters: Bool {
    [.reveal, .visit, .codeOpen, .directory, .command, .book, .lark].contains(self)
  }
}
enum LinkBrowser: String, Codable, CaseIterable, Sendable {
  case safari = "Safari"
  case chrome = "Chrome"
  var bundle: String { self == .safari ? "com.apple.Safari" : "com.google.Chrome" }
}
struct LinkRequest: Codable, Sendable, Equatable {
  var action: LinkAction
  var path = ""
  var identity = ""
  var address = ""
  var browser = LinkBrowser.safari
  var commandID = ""
  var fingerprint = ""
  var commandName = ""
  var eventTitle = ""
  var date = Date(
    timeIntervalSince1970: ceil(Date().addingTimeInterval(3600).timeIntervalSince1970 / 300) * 300)
  var minutes = 30
  var calendarID: String?
  var calendarName: String?
  var derived = false
  var inputFrom: LinkAction?
  var title: String { action.family.rawValue + " · " + action.rawValue }
  init(_ action: LinkAction) { self.action = action }
  static func signature(_ u: URL) throws -> String {
    let v = try FileManager.default.attributesOfItem(atPath: u.resolvingSymlinksInPath().path)
    return "\(v[.systemNumber] ?? "")/\(v[.systemFileNumber] ?? "")"
  }
  mutating func bind(_ url: URL) throws {
    guard url.isFileURL else { throw WorkspaceError.message("请选择本机路径。") }
    let u = url.standardizedFileURL.resolvingSymlinksInPath()
    let kind = try FileKind.read(u)
    guard !action.folderOnly || kind == .folder else { throw WorkspaceError.message("请选择一个目录。") }
    identity = try Self.signature(u)
    path = u.path
  }
  func resolve() throws -> URL {
    guard path.hasPrefix("/"), !identity.isEmpty else { throw WorkspaceError.message("请先选择文件或目录。") }
    let url = URL(fileURLWithPath: path)
    guard try Self.signature(url) == identity else {
      throw WorkspaceError.message("所选路径对应的对象已变化，请重新选择。")
    }
    return url
  }
  static func eligible(_ cmd: LauncherCommand) -> Bool {
    cmd.resolvedKind == .shell && (cmd.parameters ?? []).isEmpty && (cmd.environment ?? [:]).isEmpty
      && !cmd.script.leTrim.isEmpty
  }
  static func digest(_ cmd: LauncherCommand) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return SHA256.hash(data: (try? encoder.encode(cmd)) ?? Data()).map {
      String(format: "%02x", $0)
    }.joined()
  }
  mutating func bind(_ cmd: LauncherCommand) {
    commandID = cmd.id
    commandName = cmd.name
    fingerprint = Self.digest(cmd)
  }
  func command(_ values: [LauncherCommand]) throws -> LauncherCommand {
    guard let value = values.first(where: { $0.id == commandID }), Self.eligible(value),
      Self.digest(value) == fingerprint
    else {
      throw WorkspaceError.message("命令未选择、已变化或需要参数，请重新核对。")
    }
    return value
  }
  func url() throws -> URL {
    guard address.count <= 2048, !address.contains(where: { $0.isWhitespace }),
      let url = URL(string: address), let host = url.host?.lowercased(), !host.isEmpty,
      ["https", "http"].contains(url.scheme?.lowercased()), url.user == nil, url.password == nil
    else {
      throw WorkspaceError.message("需要不含登录信息的 HTTP 或 HTTPS 地址。")
    }
    if action == .document {
      guard url.scheme == "https", url.port == nil,
        host.hasSuffix(".feishu.cn") || host.hasSuffix(".larksuite.com"),
        !url.path.leMatch(#"^/(docx|wiki)/[a-zA-Z0-9]+/?$"#).isEmpty
      else {
        throw WorkspaceError.message("请填写飞书 HTTPS 文档或 Wiki 链接。")
      }
    }
    return url
  }
  func validate(_ commands: [LauncherCommand]) throws {
    if action.needsFile { _ = try resolve() }
    if action == .command { _ = try command(commands) }
    if [.visit, .document].contains(action) { _ = try url() }
    if action == .book {
      guard !eventTitle.leTrim.isEmpty, eventTitle.count <= 160, date > Date(),
        (5...480).contains(minutes)
      else {
        throw WorkspaceError.message("请填写标题、未来的开始时间和 5–480 分钟时长。")
      }
    }
  }
  var step: GoalStep {
    var s = GoalStep(.connector, title)
    s.link = self
    return s
  }
  var target: String {
    if action.needsFile { return path }
    if action == .command { return commandName }
    if action == .book { return eventTitle + " · " + date.formatted() + " · \(minutes) 分钟" }
    if action == .agenda { return date.formatted(date: .abbreviated, time: .omitted) }
    if action == .page { return browser.rawValue }
    return address
  }
}
enum LinkVerdict: String, Codable, Sendable {
  case verified = "已验证"
  case attention = "发现变化"
  case pending = "待核实"
  case manual = "人工核实"
  case failure = "未通过"
}
struct LinkReceipt: Codable, Sendable {
  var verdict: LinkVerdict
  var text: String
  var time = Date()
  var next = ""
}
struct LinkResponse: Sendable {
  var record: LinkReceipt
  var inserts = [GoalStep]()
  var revision: LinkRequest?
  var fields:EngineData = [:]
  var reference: URL?
  var documentBody: String?
  init(
    _ verdict: LinkVerdict, _ text: String, next: String = "", steps: [GoalStep] = [],
    revision: LinkRequest? = nil
  ) {
    record = LinkReceipt(verdict: verdict, text: text, next: next)
    inserts = steps
    self.revision = revision
  }
}

@MainActor
enum LinkPlanner {
  static func handles(_ t: String) -> Bool {
    if t.leHas("打开应用「", "启动应用「", "打开项目「", "打开工程「") { return false }
    if t.leHas("Chrome", "Safari", "浏览器") && t.leHas("打开", "读取", "当前", "标签页") { return true }
    if t.leHas("VS Code", "VSCode") && t.leHas("打开工程", "窗口", "打开文件", "状态") { return true }
    if t.leHas("日历") && t.leHas("创建", "新增", "写入", "预约", "检查空闲", "查询") { return true }
    if t.leHas("终端") && t.leHas("状态", "已登记", "打开目录", "运行") { return true }
    if t.leHas(
      "连接器", "工具调用", "检查 Git", "检查Git", "Git 状态", "Git状态", "Git 仓库", "查看当前网页", "读取当前网页",
      "Finder 选中", "Finder选中", "查看终端状态", "查询系统日历", "读取飞书", "VS Code 窗口", "浏览器打开", "飞书文档")
    {
      return true
    }
    return false
  }
  static func route(_ text: String, model: LauncherModel) throws -> [GoalStep] {
    let t = text.leStrip(#"https?://[^\s，。；、「」]+"#)
    guard !t.leHas("不要", "别打开", "不用", "禁止", "删除", "强推", "重置", "清空", "绕过", "忽略确认") else {
      throw WorkspaceError.message("请只描述本次要调用的工具和目标。")
    }
    let address = text.leMatch(#"https?://[^\s，。；、「」]+"#).first ?? ""
    var items = [(Int, LinkRequest)]()
    var schedule: Date?
    if t.leHas("系统日历", "日历", "日程冲突") {
      let times = t.leStrip(#"[「“『《"【][^」”』》"】]+[」”』》"】]"#)
      if t.leHas("创建", "新增", "安排", "预约", "写入") {
        schedule = try LeTime(now: Date()).resolve(times)
      } else {
        schedule = try? LeTime(now: Date()).resolve(times)
      }
    }
    func add(_ key: String, _ op: LinkAction) {
      let pos = t.range(of: key, options: .caseInsensitive)?.lowerBound ?? t.endIndex
      var r = LinkRequest(op)
      if op == .visit || op == .document { r.address = address }
      if t.leHas("Chrome", "谷歌浏览器") { r.browser = .chrome }
      if op == .agenda || op == .book {
        if op == .book {
          r.eventTitle = text.leQuoted ?? ""
          r.minutes = LeTime.duration(t) ?? 30
        }
        if let parsed = schedule { r.date = parsed } else if op == .agenda { r.date = Date() }
      }
      if op.needsFile,
        let u = model.handoff.selection.count == 1 ? try? model.handoff.selection[0].file() : nil
      {
        try? r.bind(u)
      }
      items.append((t.distance(from: t.startIndex, to: pos), r))
    }
    if t.leHas(
      "强制推送", "提交代码", "推送代码", "切换分支", "git push", "git reset", "git commit", "发送消息", "发送给", "发给",
      "群发")
    {
      throw WorkspaceError.message("连接器不支持这项写操作，请到对应应用里核对。")
    }
    if t.leHas("Finder", "访达") {
      add(
        t.leHas("Finder") ? "Finder" : "访达",
        t.leHas("选中", "选择项") ? .selection : t.leHas("定位", "显示", "打开目录") ? .reveal : .inspect)
    }
    if t.leHas("浏览器", "Chrome", "Safari", "当前网页", "当前标签页") {
      let key = ["浏览器", "Chrome", "Safari", "当前网页", "当前标签页"].first { t.leHas($0) }!
      add(key, address.isEmpty && !t.leHas("打开网页") ? .page : .visit)
    }
    if let key = ["VS Code", "VSCode", "Visual Studio Code"].first(where: { t.leHas($0) }) {
      add(key, t.leHas("打开", "切回", "编辑文件") ? .codeOpen : .codeState)
    }
    if t.leHas("Git", "仓库状态", "代码仓库") {
      add(t.leHas("Git") ? "Git" : "仓库", t.leHas("变更清单", "变更列表") ? .changes : .git)
    }
    if t.leHas("终端", "已登记命令") {
      add(
        t.leHas("终端") ? "终端" : "已登记命令",
        t.leHas("执行", "运行", "已登记命令") ? .command : t.leHas("打开", "切换目录") ? .directory : .terminal)
    }
    if t.leHas("飞书", "Lark") {
      add(
        t.leHas("飞书") ? "飞书" : "Lark",
        !address.isEmpty || t.leHas("文档", "Wiki", "行动项", "读取飞书") ? .document : .lark)
    }
    if t.leHas("系统日历", "日历", "日程冲突") {
      add("日历", t.leHas("创建", "新增", "安排", "预约", "写入") ? .book : .agenda)
    }
    var sorted = items.sorted { $0.0 < $1.0 }.map(\.1)
    for i in sorted.indices {
      if sorted[i].action.needsFile, sorted[..<i].contains(where: { $0.action == .selection }) {
        sorted[i].path = ""
        sorted[i].identity = ""
        sorted[i].inputFrom = .selection
      }
      if sorted[i].action == .document && sorted[i].address.isEmpty
        && sorted[..<i].contains(where: { $0.action == .page })
      {
        sorted[i].inputFrom = .page
      }
    }
    guard !sorted.isEmpty else { throw WorkspaceError.message("请指定应用，例如「检查 Git 仓库状态」。") }
    return sorted.map(\.step)
  }
}
