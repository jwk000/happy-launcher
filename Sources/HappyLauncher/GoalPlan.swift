import AppKit

enum GoalOp: String, Codable, Sendable {
  case intelligent = "智能执行"
  case connector = "应用连接器"
  case files = "比对两份配置"
  case pictures = "比对两张图片"
  case list = "整理资源清单"
  case meeting = "提取行动项"
  case ocr = "识别图片文字"
  case recipe = "运行处理步骤"
  case revision = "等待修订稿"
  case app = "打开应用"
  case project = "打开工程入口"
  case review = "人工复核"
  case tasks = "创建跟进待办"
  case wait = "跟踪待办完成"
  case timer = "定时继续"
  case note = "生成报告便签"
  case textEdit = "在文本编辑中打开报告"
  case device = "准备设备发送草稿"
  var material: Bool { [.files, .pictures, .list, .meeting, .ocr, .recipe].contains(self) }
  var external: Bool { [.app, .project, .textEdit, .device].contains(self) }
  var icon: String {
    switch self {
    case .intelligent: "sparkles"
    case .connector: "point.3.connected.trianglepath.dotted"
    case .files: "doc.on.doc"
    case .pictures, .ocr: "photo.on.rectangle"
    case .list, .recipe: "arrow.triangle.branch"
    case .meeting, .tasks, .wait: "checklist"
    case .app, .project: "macwindow"
    case .review: "hand.raised"
    case .timer: "clock"
    case .note: "note.text"
    case .revision, .textEdit: "doc.text"
    case .device: "paperplane"
    }
  }
  var instruction: String {
    switch self {
    case .intelligent: "仅使用本次授权的工具和输入。"
    case .connector: "核对目标和权限后调用，按实际返回结果继续。"
    case .files: "在接力盘按旧、新顺序选两份 UTF-8 文本、JSON 或 CSV。"
    case .pictures: "选择两张截图或图片，统计差异像素、比例与范围。"
    case .list: "选择文本或清单文件，合并、清理空行、去重并排序。"
    case .meeting: "选择会议记录、截图或文本文件，核对候选后再建待办。"
    case .ocr: "选择截图或图片，在本机识别文字。"
    case .recipe: "只使用工作流的处理步骤，文字结果留在本任务。"
    case .app, .project: "只请求打开入口，应用内的工作需由你完成并确认。"
    case .device: "仅准备报告草稿，发送和收件人需另行确认。"
    case .revision: "在文本编辑中修改副本并保存，小乐检测到变化会请你核对。"
    case .textEdit: "将当前报告保存为本地文本副本，交给 macOS 文本编辑打开。"
    case .review: "核对前面步骤的结果，可记录意见或转为待办后再审。"
    case .tasks: "每行一条，确认后写入本地待办。"
    case .wait: "所有关联待办完成后自动推进。"
    case .timer: "到点自动推进，应用退出期间不执行。"
    case .note: "汇总完成记录、差异与人工意见，写入便签。"
    }
  }
}
struct GoalStep: Codable, Identifiable, Sendable {
  var id = UUID()
  var op: GoalOp
  var link: LinkRequest?
  var receipt: LinkReceipt?
  var title: String
  var materials = [SceneMaterial]()
  var output = ""
  var ended: Date?
  var flow: HandoffFlow?
  var project: ProjectEntry?
  var path: String?
  var bundle: String?
  var minutes = 15
  var until: Date?
  var tasks = [PlanItem]()
  var attempted = false
  init(_ op: GoalOp, _ title: String? = nil) {
    self.op = op
    self.title = title ?? op.rawValue
  }
  var key: String { id.uuidString }
  var label: String { link?.title ?? (title == op.rawValue ? title : op.rawValue + " · " + title) }
}
enum GoalState: String, Codable, Sendable {
  case running = "执行中"
  case input = "等待材料"
  case decision = "等你确认"
  case tracking = "跟进中"
  case paused = "已暂停"
  case blocked = "需要处理"
  case finished = "已完成"
  case cancelled = "已取消"
  var terminal: Bool { self == .finished || self == .cancelled }
  var needsUser: Bool { self == .input || self == .decision || self == .blocked }
}
struct GoalJob: Codable, Identifiable, Sendable {
  var id = UUID()
  var workspace: String
  var title: String
  var steps: [GoalStep]
  var engine:EngineRun?
  var state = GoalState.running
  var created = Date()
  var updated = Date()
  var cursor = 0
  var detail = ""
  var snooze: Date?
  var current: GoalStep? { steps.indices.contains(cursor) ? steps[cursor] : nil }
  var progress: Double { Double(cursor) / Double(max(1, steps.count)) }
  var summary: String {
    let finished = steps.prefix(cursor)
    if let revision = finished.last(where: { $0.op == .revision }) { return revision.output }
    let safeTitle =
      steps.contains(where: { $0.link != nil })
      ? title.leStrip(#"https?://[^\s，。；、「」]+"#, "[目标链接]") : title
    var parts = [safeTitle]
    for step in finished where step.op != .note {
      parts.append(step.label + "\n" + step.output)
    }
    return parts.joined(separator: "\n\n")
  }
}
struct GoalBook: Codable {
  var version = 1
  var jobs = [GoalJob]()
}
@MainActor
enum GoalPlan {
  static func build(_ text: String, model: LauncherModel, imported: [PlanItem] = []) throws
    -> GoalJob
  {
    let goal = text.leTrim.leStrip(
      #"^(?:小乐[，,\s]*)?(?:请)?(?:帮我)?(?:新建)?(?:持续任务|持续跟进|跟进目标|启动目标|目标)[：:\s]*"#
    ).leTrim
    guard !goal.isEmpty, goal.count <= 600 else { throw WorkspaceError.message("请用 1–600 字描述目标。") }
    var steps = [GoalStep]()
    func add(_ op: GoalOp, _ title: String? = nil) { steps.append(GoalStep(op, title)) }
    if imported.isEmpty,
      goal.hasPrefix("跟进待办") || goal.hasPrefix("跟踪待办") || goal.hasPrefix("等待待办")
        || goal.hasPrefix("待办「")
    {
      guard let name = goal.leQuoted else { throw WorkspaceError.message("请用「」标明要跟踪的待办标题。") }
      let matched = model.planner.book.plans.filter {
        !$0.done && !$0.event && $0.title.leKey == name.leKey
      }
      guard matched.count == 1 else { throw WorkspaceError.message("未找到唯一的未完成待办，请核对标题。") }
      var wait = GoalStep(.wait, "已有待办")
      wait.tasks = matched
      steps.append(wait)
      add(.review, "复核待办结果")
    } else if imported.isEmpty, !goal.leHas("打开应用「", "启动应用「", "打开项目「", "打开工程「"),
      LinkPlanner.handles(goal)
        || goal.leHas(
          "浏览器", "Finder", "VS Code", "VSCode", "终端", "飞书", "系统日历", "Safari", "Chrome", "Git ",
          "Git仓库", "Git状态")
    {
      steps = try LinkPlanner.route(goal, model: model)
      add(.review, "核对工具结果和后续行动")
    } else if !imported.isEmpty {
      var create = GoalStep(.tasks, "拆解后的行动项")
      create.tasks = imported
      steps.append(create)
      add(.wait)
      add(.review, "核对所有行动项的交付结果")
    } else {
      guard !goal.leHas("不要", "不用", "禁止", "别打开", "删除", "直接执行", "脚本", "终端命令", "清空", "覆盖文件") else {
        throw WorkspaceError.message("请只描述要推进的目标。删除、覆盖、脚本和未确认的发送不能自动执行。")
      }
      if let name = goal.leMatch(#"(?:打开|启动)(?:应用|软件|工程|项目)?[「“"]([^」”"]+)[」”"]"#).dropFirst().first
      {
        if goal.leHas("打开工程", "打开项目") {
          let options = model.projects.entries.filter { $0.title.leKey == name.leKey }
          guard options.count == 1, let target = options.first else {
            throw WorkspaceError.message("请核对工程名称，或从下方入口列表添加。")
          }
          steps.append(project(target))
        } else {
          let options = model.finder.apps.filter {
            $0.title.leKey == name.leKey || $0.aliases.contains(name.leKey)
              || $0.customAlias?.leKey == name.leKey
          }
          guard options.count == 1, let hit = options.first, let launch = application(hit) else {
            throw WorkspaceError.message("未唯一匹配应用。可在计划里从应用列表添加。")
          }
          steps.append(launch)
        }
      }
      let acceptance = goal.leHas("验收", "版本检查", "上线检查", "发布检查", "版本回归")
      let images = goal.leHas("双图", "两张图", "截图", "图片", "界面对比", "UI对比")
      let files = goal.leHas("配置", "两份文件", "比对文件", "对比文件", "CSV", "JSON", "文本比较")
      let meeting = goal.leHas("会议", "纪要", "行动项", "提取待办")
      let ocr = goal.leHas("识字", "OCR", "识别文字", "提取文字")
      if let name = goal.leMatch(#"(?:运行|使用|执行)工作流[「“"]([^」”"]+)[」”"]"#).dropFirst().first {
        guard let flow = model.handoff.flows.first(where: { $0.name == name }), !flow.steps.isEmpty
        else { throw WorkspaceError.message("找不到可用的工作流，请检查完整名称。") }
        steps.append(recipe(flow))
      }
      if files || (acceptance && !images) { add(.files) }
      if (images && !ocr && !meeting) || (acceptance && !files) { add(.pictures) }
      if ocr && !meeting { add(.ocr) }
      if goal.leHas("整理清单", "资源清单", "整理资源", "去重", "整理名单") { add(.list) }
      if meeting {
        add(.meeting)
        add(.tasks, "会议跟进")
        add(.wait)
      }
      if steps.isEmpty && !goal.leHas("分钟后", "小时后") {
        let lines = goal.leStrip(#"(?:然后|接着|再帮我|[、，,；;\n])"#, "\n").split(separator: "\n").map {
          String($0).leTrim
        }.filter { !$0.isEmpty }
        guard lines.count <= 20 else { throw WorkspaceError.message("请将目标分为最多 20 条行动项。") }
        var step = GoalStep(.tasks, "目标行动项")
        step.tasks = lines.map { PlanItem(title: $0) }
        steps.append(step)
        add(.wait)
      }
      if goal.leHas("分钟后", "小时后"), let minutes = LeTime.duration(goal) {
        guard (1...1440).contains(minutes) else { throw WorkspaceError.message("定时继续最多等待 24 小时。") }
        var timer = GoalStep(.timer)
        timer.minutes = minutes
        steps.append(timer)
      }
      if steps.isEmpty { throw WorkspaceError.message("请补充有效的目标或等待时长。") }
      add(.review, acceptance ? "差异符合预期，可以通过验收吗？" : "请核对处理结果和未决问题")
    }
    let editor = imported.isEmpty && goal.leHas("文本编辑", "TextEdit")
    let revision = editor && goal.leHas("修订", "改稿", "修改", "改完", "保存后", "回传", "收回")
    if revision {
      add(.textEdit)
      add(.revision)
    }
    add(.note)
    if editor && !revision { add(.textEdit) }
    if imported.isEmpty && goal.leHas("发到设备", "发送到设备", "发给设备", "跨设备") {
      add(.device)
      add(.review, "请在设备页核实发送结果")
    }
    return GoalJob(workspace: model.store.activeWorkspace.id, title: goal, steps: steps)
  }
  static func recipe(_ flow: HandoffFlow) -> GoalStep {
    var s = GoalStep(.recipe, flow.name)
    s.flow = flow
    return s
  }
  static func project(_ entry: ProjectEntry) -> GoalStep {
    var s = GoalStep(.project, entry.title)
    s.project = entry
    return s
  }
  static func application(_ hit: SearchHit) -> GoalStep? {
    guard case .app(let url, let bundle) = hit.target else { return nil }
    var s = GoalStep(.app, hit.title)
    s.path = url.path
    s.bundle = bundle
    return s
  }
}
enum GoalWork {
  static func analyze(_ step: GoalStep, folder: URL) throws -> String {
    let items = try HandoffItem.checked(step.materials.map { try $0.restore(in: folder) })
    try Task.checkCancellation()
    let result: String
    switch step.op {
    case .files:
      guard items.count == 2 else { throw WorkspaceError.message("请按旧版、新版顺序选择两份配置。") }
      let values = try items.map { item -> String in
        if case .text(let value) = item.content { return value }
        return try TextTools.read(item.file())
      }
      let ext = items.compactMap { try? $0.file().pathExtension.lowercased() }
      let rule: TextOperation =
        ext == ["csv", "csv"]
        ? .csvCompare
        : ext == ["json", "json"] ? .jsonCompare : ext == ["tsv", "tsv"] ? .tsvCompare : .compare
      result = try TextRule(operation: rule, other: values[1]).process(values[0])
    case .pictures:
      guard items.count == 2 else { throw WorkspaceError.message("请选择两张图片。") }
      result = try text(HandoffStep(op: .diffReport).apply(items))
    case .meeting: result = try LeExtraction.candidates(items).map(\.title).joined(separator: "\n")
    case .list:
      let values = try items.map { item -> String in
        if case .text(let t) = item.content { return t }
        return try TextTools.read(item.file())
      }
      result = try [TextOperation.trim, .clean, .unique, .sort].reduce(
        values.joined(separator: "\n")
      ) { try TextRule(operation: $1).process($0) }
    case .ocr: result = try text(HandoffStep(op: .ocr).apply(items))
    case .recipe:
      guard let flow = step.flow, !flow.steps.isEmpty else {
        throw WorkspaceError.message("请重新选择工作流。")
      }
      var recipe = flow
      recipe.destination = .text
      try recipe.validate(items)
      var next = items
      for op in flow.steps {
        try Task.checkCancellation()
        next = try op.apply(next)
      }
      result = try text(next)
    default: throw WorkspaceError.message("这一步不支持材料处理。")
    }
    guard !result.leTrim.isEmpty else { throw WorkspaceError.message("没有可记录的结果。") }
    guard result.utf8.count <= 256 * 1024 else {
      throw WorkspaceError.message("结果超过 256 KiB，请缩小材料范围。")
    }
    for material in step.materials where material.issue(in: folder) != nil {
      throw WorkspaceError.message("处理时材料发生变化，请重新选择。")
    }
    return result
  }
  static func text(_ values: [HandoffItem]) throws -> String {
    try values.map { item -> String in
      guard case .text(let text) = item.content else { throw WorkspaceError.message("持续任务需要文字结果。") }
      return text
    }.joined(separator: "\n")
  }
}
