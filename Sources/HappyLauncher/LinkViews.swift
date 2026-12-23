import EventKit
import SwiftUI

extension LinkFamily {
  var tint: Color {
    switch self {
    case .finder, .code: .blue
    case .browser: Color.launcherAccent
    case .git: .orange
    case .shell: .indigo
    case .lark: .cyan
    case .calendar: .pink
    }
  }
  @MainActor var availability: String {
    func state(_ id: String) -> String {
      if !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty {
        return "运行中"
      }
      return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil ? "已安装" : "未发现"
    }
    switch self {
    case .finder: return state("com.apple.finder")
    case .browser:
      return
        "Safari · \(state(LinkBrowser.safari.bundle))\nChrome · \(state(LinkBrowser.chrome.bundle))"
    case .code: return state("com.microsoft.VSCode")
    case .git:
      return FileManager.default.isExecutableFile(atPath: "/usr/bin/git") ? "本机 Git" : "未安装"
    case .shell: return state("com.apple.Terminal")
    case .lark:
      return state("com.electron.lark") + (LinkFeishu.binary == nil ? " · 缺少 CLI" : " · 检测到 CLI")
    case .calendar:
      switch EKEventStore.authorizationStatus(for: .event) {
      case .fullAccess: return "已授权"
      case .notDetermined: return "使用时授权"
      default: return "需要完整访问"
      }
    }
  }
}

struct LinkMenuButton: View {
  @ObservedObject var hub: GoalCenter
  var family: LinkFamily? = nil
  @State private var show = false
  var body: some View {
    Button {
      show = true
    } label: {
      Label(family == nil ? "连接器" : "查看", systemImage: "square.grid.2x2")
    }
    .fixedSize().sheet(isPresented: $show) { LinkCatalog(hub: hub, choice: family ?? .git) }
  }
}
struct LinkCatalog: View {
  @ObservedObject var hub: GoalCenter
  @Environment(\.dismiss) private var dismiss
  @State var choice = LinkFamily.git
  @State private var revision = 0
  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      HStack {
        CompanionFace(headphones: false).frame(width: 37, height: 37)
        VStack(alignment: .leading, spacing: 3) {
          Text("应用连接器").font(.title2.bold())
          Text("选择工具加入计划，调用前再确认目标。").font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          revision += 1
        } label: {
          Image(systemName: "arrow.clockwise")
        }.help("刷新应用状态")
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      HStack(alignment: .top, spacing: 17) {
        VStack(alignment: .leading, spacing: 5) {
          ForEach(LinkFamily.allCases, id: \.self) { family in
            Button {
              choice = family
            } label: {
              HStack {
                Image(systemName: family.icon).frame(width: 23).foregroundStyle(family.tint)
                Text(family.rawValue).fontWeight(choice == family ? .bold : .regular)
                Spacer()
              }.padding(10).background(
                choice == family ? family.tint.opacity(0.13) : .clear,
                in: RoundedRectangle(cornerRadius: 9)
              ).contentShape(Rectangle())
            }.buttonStyle(.plain)
          }
        }.frame(width: 138)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 13) {
            HStack {
              Label(choice.rawValue, systemImage: choice.icon).font(.title3.bold()).foregroundStyle(
                choice.tint)
              Spacer()
              Text(choice.availability).font(.caption).foregroundStyle(.secondary).id(revision)
            }
            ForEach(choice.tools, id: \.self) { tool in
              VStack(alignment: .leading, spacing: 9) {
                HStack {
                  Text(tool.rawValue).font(.headline)
                  Spacer()
                  Text(tool.alters ? "需确认" : "只读").font(.caption.bold()).foregroundStyle(
                    tool.alters ? Color.orange : Color.launcherAccent)
                }
                Text(tool.explanation).font(.callout).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
                Button(hub.editing && hub.draft != nil ? "加入当前计划" : "用此工具创建任务", systemImage: "plus")
                {
                  hub.composeLink(tool, append: hub.editing)
                  dismiss()
                }.controlSize(.small)
              }.frame(maxWidth: .infinity, alignment: .leading).padding(13).launcherCard(radius: 12)
            }
            if choice == .code || choice == .lark {
              Button("设置辅助功能权限") { hub.model.projects.requestPermission() }
            }
            if choice == .lark {
              Text("CLI 需单独登录。只访问你指定的文档，最多显示 320 字摘录。").font(.caption).foregroundStyle(.secondary)
            }
          }.padding(2)
        }
      }
      Divider()
      Label("目标和结果保存在本机任务里，报告便签沿用你的同步设置。", systemImage: "lock").font(.caption).foregroundStyle(
        .secondary)
    }.padding(22).frame(width: 575, height: 485).launcherPresentation()
  }
}

struct LinkEditor: View {
  @ObservedObject var hub: GoalCenter
  let stepID: UUID
  var request: LinkRequest
  var onEdit:((LinkRequest)->Void)? = nil
  private func store(_ next:LinkRequest) {
    if let onEdit {onEdit(next)} else {hub.updateLink(stepID,next)}
  }
  private func binding<T>(_ key: WritableKeyPath<LinkRequest, T>) -> Binding<T> {
    Binding(
      get: { request[keyPath: key] },
      set: { value in
        var link = onEdit == nil ? hub.draft?.steps.first(where: { $0.id == stepID })?.link ?? request : request
        link[keyPath: key] = value
        store(link)
      })
  }
  private func choose(_ url: URL) {
    do {
      var value = request
      try value.bind(url)
      store(value)
    } catch { hub.linkError(error.localizedDescription) }
  }
  var body: some View {
    let op = request.action
    VStack(alignment: .leading, spacing: 9) {
      if let source = request.inputFrom {
        Label("使用上一步的「" + source.rawValue + "」结果，调用前核对。", systemImage: "arrow.turn.down.right")
          .font(.caption).foregroundStyle(Color.launcherAccent)
      }
      if op.needsFile && request.inputFrom == nil {
        HStack {
          Button(op.folderOnly ? "选择目录…" : "选择文件或目录…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = !op.folderOnly
            panel.canChooseDirectories = true
            if panel.runModal() == .OK, let url = panel.url { choose(url) }
          }
          if !hub.model.git.repositories.isEmpty {
            Menu("已登记仓库") {
              ForEach(hub.model.git.repositories) { repo in
                Button(repo.title) {
                  do { choose(try repo.resource.resolvedURL()) } catch { hub.linkError("仓库路径失效。") }
                }
              }
            }.fixedSize()
          }
        }
        if !request.path.isEmpty { Text(request.path).font(.caption).textSelection(.enabled) }
      }
      if op == .visit || op == .page {
        Picker("浏览器", selection: binding(\.browser)) {
          ForEach(LinkBrowser.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.fixedSize()
      }
      if (op == .document || op == .visit) && request.inputFrom == nil {
        VoiceTextField(op == .visit ? "https://…" : "飞书文档或 Wiki 链接", text: binding(\.address))
          .textFieldStyle(.roundedBorder)
        Text("链接保存在本机，请勿填入含密钥或临时登录凭据的地址。").font(.caption).foregroundStyle(.secondary)
      }
      if op == .command {
        let available = hub.model.commands.commands.filter(LinkRequest.eligible)
        Menu(request.commandName.isEmpty ? "选择已登记脚本" : request.commandName) {
          ForEach(available) { cmd in
            Button(cmd.name) {
              var r = request
              r.bind(cmd)
              store(r)
            }
          }
        }
        if available.isEmpty { Text("请先在命令管理中添加无参数、无自定义环境的脚本。").font(.callout) }
        if let c = try? request.command(available) { LinkScript(command: c) }
      }
      if op == .agenda || op == .book {
        if op == .book {
          VoiceTextField("日程标题", text: binding(\.eventTitle)).textFieldStyle(.roundedBorder)
          Stepper("\(request.minutes) 分钟", value: binding(\.minutes), in: 5...480, step: 5)
            .fixedSize()
        }
        DatePicker(
          op == .book ? "开始" : "日期", selection: binding(\.date),
          displayedComponents: op == .book ? [.date, .hourAndMinute] : [.date]
        ).fixedSize()
      }
    }.controlSize(.small)
  }
}
struct LinkScript: View {
  let command: LauncherCommand
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text("工作目录 · " + (command.workingDirectory ?? FileManager.default.currentDirectoryPath)).font(
        .caption)
      Text(verbatim: command.script).font(.system(.callout, design: .monospaced)).textSelection(
        .enabled
      )
      .padding(9).frame(maxWidth: .infinity, alignment: .leading).launcherCard(radius: 9)
    }
  }
}
struct LinkGate: View {
  @ObservedObject var hub: GoalCenter
  let job: GoalJob
  let step: GoalStep
  let req: LinkRequest
  private var actionName: String {
    if req.action == .book { return req.calendarID == nil ? "检查可用时间" : "确认写入系统日历" }
    if req.action == .command { return step.attempted ? "重新运行脚本" : "确认运行脚本" }
    if req.action == .document { return "读取指定文档" }
    if req.action.alters { return step.attempted ? "再次调用" : "确认调用" }
    return "确认读取"
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !req.target.isEmpty {
        Text(verbatim: req.target).textSelection(.enabled).fontWeight(.medium)
      }
      if let name = req.calendarName { Text("将写入 · " + name).foregroundStyle(.orange) }
      if let record = step.receipt { LinkBadge(record: record) }
      if req.action == .command, let cmd = try? req.command(hub.model.commands.commands) {
        LinkScript(command: cmd)
      }
      if req.action == .document { Text("将保存摘录和候选事项到本机任务，关闭任务不会自动删除记录。").font(.caption) }
      if step.attempted && req.action.alters {
        Text("请先核对上次结果，再决定是否重复调用。").font(.callout).foregroundStyle(.orange)
      }
      HStack {
        Button(actionName) { hub.invoke(job.id, step.id) }.buttonStyle(LauncherActionStyle())
        if step.attempted && [.visit, .directory, .codeOpen, .reveal, .lark].contains(req.action) {
          Button("只复查") { hub.invoke(job.id, step.id, checkOnly: true) }
        }
        if req.action == .codeState || req.action == .codeOpen || req.action == .lark {
          Button("辅助功能授权") { hub.model.projects.requestPermission() }.buttonStyle(.link)
        }
      }.disabled(hub.working != nil)
      if step.attempted {
        DisclosureGroup("已在外部核实") {
          VoiceTextField("填写实际结果，记录为人工核实", text: $hub.comments).textFieldStyle(.roundedBorder)
          Button("记录并继续") { hub.verifyManually(job.id, step.id, note: hub.comments) }.disabled(
            hub.comments.leTrim.isEmpty || hub.working != nil)
        }.font(.callout)
      }
    }
  }
}
struct LinkBadge: View {
  let record: LinkReceipt
  var body: some View {
    HStack {
      Label(
        record.verdict.rawValue,
        systemImage: record.verdict == .verified ? "checkmark.seal.fill" : "info.circle.fill"
      ).foregroundStyle(record.verdict == .verified ? Color.launcherAccent : .orange)
      Text(record.time, style: .time).foregroundStyle(.secondary)
    }.font(.caption.bold())
  }
}
