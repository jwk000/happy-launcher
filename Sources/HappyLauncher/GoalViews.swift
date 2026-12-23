import SwiftUI

struct GoalAlert: View {
  @ObservedObject var hub: GoalCenter
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let job = hub.active.first(where: { $0.id == hub.alertID }) {
        HStack {
          CompanionFace(headphones: false).frame(width: 26, height: 26)
          Text("小乐 · " + job.state.rawValue).font(.headline)
          Spacer()
          Button {
            hub.dismissAlert()
          } label: {
            Image(systemName: "xmark.circle")
          }.buttonStyle(.plain)
        }
        Text(job.title).lineLimit(1).fontWeight(.medium)
        Text(job.current?.label ?? "").foregroundStyle(.secondary).lineLimit(1)
        HStack {
          Button("10 分钟后") { hub.snooze(job.id) }
          Spacer()
          Button("查看并处理") {
            hub.dismissAlert()
            hub.show(job.id)
          }.buttonStyle(LauncherActionStyle())
        }
      }
    }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
      .launcherPanel()
  }
}

struct GoalCardLink: View {
  @ObservedObject var hub: GoalCenter
  var body: some View {
    if let job = hub.attention {
      Button {
        hub.show(job.id)
      } label: {
        VStack(alignment: .leading, spacing: 4) {
          Text(job.state.rawValue + " · " + job.title).lineLimit(1)
          ProgressView(value: job.progress)
        }
      }.buttonStyle(.plain)
    } else {
      Button("持续任务", systemImage: "point.3.connected.trianglepath.dotted") { hub.show() }
        .buttonStyle(.plain)
    }
  }
}

enum GoalFilter: String, CaseIterable {
  case all = "全部任务", waiting = "等待确认", active = "进行中", paused = "已暂停", history = "执行历史"
  func matches(_ state: GoalState) -> Bool {
    switch self {
    case .all: true
    case .waiting: state.needsUser
    case .active: state == .running || state == .tracking
    case .paused: state == .paused
    case .history: state.terminal
    }
  }
}

struct GoalBoard: View {
  @State private var filter = GoalFilter.all
  @State private var replaceDraft = false
  @ObservedObject var hub: GoalCenter
  @ObservedObject var store: WorkspaceStore
  let compact: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !hub.notice.isEmpty {
        Label(hub.notice, systemImage: "exclamationmark.circle").foregroundStyle(.orange).lineLimit(
          3)
      }
      let jobs = hub.jobs.filter { filter.matches($0.state) }
      HStack {
        if !hub.jobs.isEmpty {
          Picker("任务状态", selection: $filter) {
            ForEach(GoalFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }.labelsHidden().fixedSize().onChange(of: filter) { _, value in
            if !hub.editing, let current = hub.current, !value.matches(current.state),
               let job = hub.jobs.first(where: { value.matches($0.state) }) {
              hub.select(job.id)
            }
          }
          if compact {
            Menu {
              ForEach(jobs) { job in
                Button(job.state.rawValue + " · " + job.title) { hub.select(job.id) }
              }
            } label: {
              Label("选择 · \(jobs.count)", systemImage: "list.bullet")
            }.fixedSize().disabled(jobs.isEmpty)
          }
        }
        Spacer()
        if !compact, hub.editing, let job = hub.current {
          Button("返回进度") { hub.select(job.id) }.buttonStyle(.link)
        }
        EngineButton(hub: hub, center: hub.model.assistant)
        if !hub.editing && hub.draft != nil {
          Button("草稿") { hub.editing = true }
        } else {
          Button("新任务", systemImage: "plus") {
            if hub.editing && !hub.goal.leTrim.isEmpty { replaceDraft = true }
            else { hub.begin() }
          }.disabled(hub.editing && hub.goal.leTrim.isEmpty)
            .confirmationDialog("丢弃当前草稿并新建任务？", isPresented: $replaceDraft, titleVisibility: .visible) {
              Button("丢弃草稿", role: .destructive) { hub.begin() }
            }
        }
      }.controlSize(compact ? .small : .regular)
      HStack(alignment: .top, spacing: 16) {
        if !compact && !hub.jobs.isEmpty {
          ScrollView {
            VStack(alignment: .leading, spacing: 9) {
              ForEach(jobs) { job in
                Button {
                  hub.select(job.id)
                } label: {
                  VStack(alignment: .leading, spacing: 8) {
                    Text(job.title).fontWeight(.medium).lineLimit(2)
                    HStack {
                      Text(job.state.rawValue).foregroundStyle(
                        job.state.needsUser ? Color.orange : .secondary)
                      Spacer()
                      Text("\(job.cursor)/\(job.steps.count)")
                    }.font(.caption)
                    ProgressView(value: job.progress)
                  }.padding(12).background(
                    hub.current?.id == job.id && !hub.editing
                      ? Color.launcherAccent.opacity(0.13) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 12))
                }.buttonStyle(.plain)
              }
            }
          }.frame(width: 211).overlay {
            if jobs.isEmpty { Text("此状态下暂无任务").foregroundStyle(.secondary) }
          }
        }
        if hub.editing || hub.current == nil {
          GoalComposer(hub: hub, finder: hub.model.finder)
        } else if let job = hub.current, filter.matches(job.state) {
          GoalDetail(hub: hub, planner: hub.model.planner, tray: hub.model.handoff, job: job).id(
            job.id)
        } else {
          ContentUnavailableView {
            Label("当前筛选下未选中任务", systemImage: "checklist")
          } actions: {
            if let job = jobs.first { Button("查看首项") { hub.select(job.id) } }
            Button("显示全部") { filter = .all }
          }
        }
      }
    }.onChange(of: hub.selected) { _, _ in
      if let job = hub.current, !filter.matches(job.state) { filter = .all }
    }
  }
}

struct GoalComposer: View {
  @ObservedObject var hub: GoalCenter
  @ObservedObject var finder: SearchCenter
  static let samples = [
    ("开发环境检查", "检查 Git 仓库状态，然后用 VS Code 打开工程"),
    ("版本验收", "完成版本验收，比对两份配置和截图，记录问题并生成验收报告"),
    ("会议跟进", "整理会议纪要，提取行动项，跟踪待办完成后复核"),
    ("跨应用交付", "整理资源清单，在文本编辑中修订，保存后生成报告"),
    ("截图转文字", "识别文字，核对截图内容，生成记录便签"),
  ]
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 12) {
        Label("告诉小乐最终要完成什么", systemImage: "scope").font(.headline)
        VoiceTextField(
          "例如，完成版本验收，对比配置和截图",
          text: Binding(
            get: { hub.goal },
            set: {
              hub.goal = $0
              hub.draft = nil
            }), axis: .vertical
        )
        .lineLimit(2...4).textFieldStyle(.plain).font(.title3)
        HStack {
          Text("按步骤推进 · 需要判断时找你").font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("拆解目标", systemImage: "sparkles") { hub.plan(hub.goal) }.buttonStyle(LauncherActionStyle())
            .disabled(hub.goal.leTrim.isEmpty)
        }
      }.padding(16).launcherPanel(radius: 15)
      ScrollView {
        VStack(alignment: .leading, spacing: 11) {
          if let draft = hub.draft {
            ForEach(Array(draft.steps.enumerated()), id: \.element.id) { index, step in
              HStack(alignment: .top, spacing: 12) {
                Image(systemName: step.link?.action.family.icon ?? step.op.icon).foregroundStyle(
                  Color.launcherAccent
                ).frame(width: 23)
                VStack(alignment: .leading, spacing: 4) {
                  Text("\(index+1)  " + step.label).fontWeight(.medium)
                  Text(step.link?.action.explanation ?? step.op.instruction).foregroundStyle(
                    .secondary
                  ).font(.callout)
                  if let link = step.link {
                    LinkEditor(hub: hub, stepID: step.id, request: link)
                  }
                  if step.op == .timer {
                    Stepper(
                      "\(step.minutes) 分钟",
                      value: Binding(
                        get: { step.minutes },
                        set: { n in
                          guard hub.draft?.steps.indices.contains(index) == true else { return }
                          hub.draft?.steps[index].minutes = n
                        }), in: 1...1440
                    ).fixedSize()
                  }
                  if let flow = step.flow {
                    Text(flow.steps.map(\.title).joined(separator: " → ")).font(.caption)
                  }
                  ForEach(step.tasks) { item in Text("○ " + item.title).lineLimit(2) }
                  if !step.materials.isEmpty {
                    Text(step.materials.map(\.name).joined(separator: " → ")).foregroundStyle(Color.launcherAccent)
                      .lineLimit(2)
                    HStack {
                      if step.materials.count == 2 {
                        Button("交换顺序") { hub.draft?.steps[index].materials.reverse() }
                      }
                      Button("解除关联") { hub.draft?.steps[index].materials = [] }
                    }.buttonStyle(.link)
                  }
                }
                Spacer()
                if ![.review, .note, .tasks, .wait, .revision, .textEdit, .device].contains(step.op)
                  || (step.op == .wait && !step.tasks.isEmpty)
                {
                  Button {
                    hub.draft?.steps.removeAll { $0.id == step.id }
                  } label: {
                    Image(systemName: "minus.circle")
                  }.buttonStyle(.plain).help("移除此步")
                }
              }.padding(11).background(
                .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
            }
            Text("开始后会在本机保存目标、选定材料、处理结果和进度。文件保留引用，文字和内存图片保留副本。").font(.caption).foregroundStyle(
              .secondary)
          } else {
            Text("从一个目标开始").font(.headline)
            ForEach(Self.samples, id: \.0) { pair in
              Button {
                hub.plan(pair.1)
              } label: {
                HStack {
                  VStack(alignment: .leading, spacing: 5) {
                    Text(pair.0).fontWeight(.medium)
                    Text(pair.1).font(.callout).foregroundStyle(.secondary)
                  }
                  Spacer()
                  Image(systemName: "arrow.up.left").foregroundStyle(Color.launcherAccent)
                }.padding(12).background(
                  .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
              }.buttonStyle(.plain)
            }
            Text("也可以用逗号分开多件事，或从「问小乐」把待办计划转为持续任务。").font(.callout).foregroundStyle(.secondary)
          }
        }.padding(2).frame(maxWidth: .infinity, alignment: .leading)
      }
      if hub.draft != nil {
        HStack {
          Menu {
            Menu("应用连接器") {
              ForEach(LinkFamily.allCases, id: \.self) { group in
                Menu(group.rawValue) {
                  ForEach(group.tools, id: \.self) { op in
                    Button(op.rawValue) { hub.add(LinkRequest(op).step) }
                  }
                }
              }
            }
            Menu("打开应用") {
              ForEach(finder.apps) { app in
                Button(app.title) { if let step = GoalPlan.application(app) { hub.add(step) } }
              }
            }
            Menu("打开工程") {
              ForEach(hub.model.projects.entries) { entry in
                Button(entry.title) { hub.add(GoalPlan.project(entry)) }
              }
            }
            Menu("等待已有待办") {
              ForEach(hub.model.planner.ordered.filter { !$0.done && !$0.event }) { item in
                Button(item.title) {
                  var step = GoalStep(.wait, "已有待办")
                  step.tasks = [item]
                  hub.add(step)
                }
              }
            }
            Menu("工作流处理步骤") {
              ForEach(hub.model.handoff.flows.filter { !$0.steps.isEmpty }) { flow in
                Button(flow.name) { hub.add(GoalPlan.recipe(flow)) }
              }
            }
            ForEach([GoalOp.files, .pictures, .list, .ocr, .timer], id: \.self) { op in
              Button(op == .timer ? "等待 15 分钟" : op.rawValue) { hub.add(GoalStep(op)) }
            }
          } label: {
            Label("添加步骤", systemImage: "plus")
          }.fixedSize()
          if hub.draft?.steps.contains(where: { $0.op.material }) == true {
            Button("关联接力盘") { hub.bindTray() }.help("把当前选中的文件和文本按类型分配到处理步骤")
          }
          Spacer()
          Button("确认并开始", systemImage: "play.fill") { hub.launch() }.buttonStyle(LauncherActionStyle())
            .controlSize(.large)
        }
      }
    }.onAppear { if finder.apps.isEmpty { finder.preload() } }
  }
}

struct GoalDetail: View {
  @ObservedObject var hub: GoalCenter
  @ObservedObject var planner: DayPlanner
  @ObservedObject var tray: HandoffCenter
  let job: GoalJob
  @State private var stopping = false
  @State private var removing = false
  @State private var bypass = false
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(job.title).font(.headline).lineLimit(2).textSelection(.enabled)
          Spacer()
          Menu {
            Button("复制当前记录") { hub.model.copy(job.summary) }
            Button("记录加入接力盘") { tray.addText(job.summary, source: "持续任务") }
            if job.state.terminal {
              Button("删除记录…", role: .destructive) { removing = true }
            } else {
              if job.state.needsUser { Button("10 分钟后提醒我") { hub.snooze(job.id) } }
              Button("取消任务…", role: .destructive) { stopping = true }
            }
          } label: {
            Image(systemName: "ellipsis.circle")
          }.menuStyle(.borderlessButton).fixedSize()
        }
        ProgressView(value: job.progress)
        HStack {
          Text(job.state.rawValue).fontWeight(.semibold).foregroundStyle(
            job.state.needsUser ? Color.orange : Color.launcherAccent)
          Text("已完成 \(job.cursor)/\(job.steps.count) 步")
          Spacer()
          if !job.state.terminal {
            if job.state == .paused || job.state == .blocked {
              if job.current?.op != .intelligent || hub.model.engine.authorized(job.id) {
                Button(job.state == .paused ? "继续推进" : "重试") { hub.change(job.id, to: .running) }
                  .disabled(hub.working == job.id)
              }
            } else {
              Button("暂停") { hub.change(job.id, to: .paused) }
            }
          }
        }.font(.callout)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if let step = job.current, !job.state.terminal {
            VStack(alignment: .leading, spacing: 10) {
              Label(step.label, systemImage: step.op.icon).font(.headline)
              if !job.detail.isEmpty { Text(job.detail).font(.callout).textSelection(.enabled) }
              if let until = job.snooze { Text("下次提醒 · " + until.formatted()).font(.caption) }
              controls(step)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
              .background(Color.launcherAccent.opacity(0.085), in: RoundedRectangle(cornerRadius: 14))
          }
          if let note = job.steps.first(where: { $0.op == .note && $0.ended != nil }),
            hub.model.store.data.notes.contains(where: { $0.id == note.key })
          {
            Button("打开任务报告", systemImage: "note.text") {
              hub.model.manage(.notes, objectID: note.key)
            }.buttonStyle(LauncherActionStyle())
          }
          if let recipe=SkillRecipe.learned(job) {
            let library=hub.model.skills
            SkillDoor(library:library,page:.edit(.init(name:library.title(recipe),recipe:recipe),nil)){
              Label("存为技能",systemImage:"square.stack.3d.up.badge.plus")
            }.buttonStyle(LauncherActionStyle())
          }
          if let run = job.engine {EngineTrace(run:run)}
          Text("执行记录").font(.headline)
          ForEach(Array(job.steps.enumerated()), id: \.element.id) { i, step in
            HStack(alignment: .top, spacing: 11) {
              Image(
                systemName: i < job.cursor
                  ? "checkmark.circle.fill"
                  : i == job.cursor && !job.state.terminal ? "circle.inset.filled" : "circle"
              )
              .foregroundStyle(i <= job.cursor ? Color.launcherAccent : Color.secondary)
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(step.label).fontWeight(.medium)
                  Spacer()
                  if let date = step.ended {
                    Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                  }
                }
                if let flow = step.flow {
                  Text(flow.steps.map(\.title).joined(separator: " → ")).font(.caption)
                }
                if !step.materials.isEmpty {
                  Text(step.materials.map(\.name).joined(separator: " · ")).lineLimit(2).font(
                    .caption
                  ).foregroundStyle(.secondary)
                }
                if let record = step.receipt { LinkBadge(record: record) }
                if !step.output.isEmpty && step.ended != nil {
                  Text(String(step.output.prefix(450))).lineLimit(8).textSelection(.enabled).font(
                    .callout)
                  if step.output.count > 450 {
                    DisclosureGroup("全文") { Text(step.output).textSelection(.enabled) }
                  }
                  if step.op == .note
                    && hub.model.store.data.notes.contains(where: { $0.id == step.key })
                  {
                    Button("打开报告") { hub.model.manage(.notes, objectID: step.key) }.buttonStyle(
                      .link)
                  }
                }
              }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
              .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
          }
        }.padding(2).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .confirmationDialog("停止后续步骤？已创建的待办和便签会保留。", isPresented: $stopping) {
      Button("取消任务", role: .destructive) { hub.change(job.id, to: .cancelled) }
    }
    .confirmationDialog("删除此任务的进度、材料副本和报告副本？待办、原文件和便签会保留。", isPresented: $removing) {
      Button("删除记录", role: .destructive) { hub.remove(job.id) }
    }
    .confirmationDialog("结束对这批待办的跟踪并进入下一步？原待办保持现状。", isPresented: $bypass) {
      Button("结束跟踪") { hub.finishTracking(job.id) }
    }
  }
  @ViewBuilder func controls(_ step: GoalStep) -> some View {
    if step.op == .intelligent,let run = job.engine {
      EngineGate(hub:hub,engine:hub.model.engine,job:job,run:run,step:step)
    } else {
    switch job.state {
    case .input:
      if !tray.selection.isEmpty {
        Text(tray.selection.map(\.label).joined(separator: " · ")).lineLimit(3).font(.caption)
      }
      HStack {
        Button("选择文件…") { hub.choose(job.id) }
        Button("接力盘") { hub.model.desktop.show(.handoff) }
        Spacer()
        let items = tray.selection
        Button("使用选中项 · \(items.count)") { Task { await hub.attach(job.id, items: items) } }
          .buttonStyle(LauncherActionStyle()).disabled(items.isEmpty)
      }.disabled(hub.working != nil)
    case .decision:
      if let request = step.link {
        LinkGate(hub: hub, job: job, step: step, req: request)
      } else if step.op == .review {
        VoiceTextField("填写结论或需修复的问题", text: $hub.comments, axis: .vertical).lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
        HStack {
          Button("转待办再审") {
            hub.decide(job.id, stepID: step.id, comment: hub.comments, rework: true)
          }.disabled(hub.comments.leTrim.isEmpty)
          Spacer()
          Button("确认通过") { hub.decide(job.id, stepID: step.id, comment: hub.comments) }.buttonStyle(LauncherActionStyle())
        }
      } else if step.op == .revision {
        Text(step.output).textSelection(.enabled).font(.callout)
        Button("确认采用此稿") { hub.decide(job.id, stepID: step.id) }.buttonStyle(LauncherActionStyle())
      } else if step.op == .tasks {
        VoiceTextEditor(text: $hub.actionLines).font(.body).frame(minHeight: 95).padding(4).launcherCard(radius: 8)
        ForEach(step.tasks.filter { $0.due != nil || $0.priority }) { item in
          Text(item.title + " · " + (item.priority ? "重要 " : "") + (item.due?.formatted() ?? ""))
            .font(.caption)
        }
        if step.tasks.contains(where: { $0.due != nil || $0.priority }) {
          Text("改名会移除这一项的时间与重要标记。").font(.caption)
        }
        Button("确认创建并跟进") { hub.decide(job.id, stepID: step.id, lines: hub.actionLines) }
          .buttonStyle(LauncherActionStyle())
      } else if step.op.external {
        if let path = step.path ?? step.project?.resource?.location {
          Text(path).font(.caption).textSelection(.enabled)
        }
        HStack {
          if step.attempted { Button("已核实完成") { hub.decide(job.id, stepID: step.id) } }
          Button(step.attempted ? "再次调用" : step.op == .device ? "准备草稿" : "确认打开") {
            hub.decide(job.id, stepID: step.id, rework: step.attempted)
          }.buttonStyle(LauncherActionStyle())
        }.disabled(hub.working != nil)
      }
    case .tracking:
      if step.op == .revision, hub.draftURL(job) != nil {
        HStack {
          Button("在 Finder 中显示") { hub.revealDraft(job) }
          Button("核对当前副本") { hub.inspectRevision(job.id) }
        }
      }
      ForEach(step.tasks) { linked in
        if let task = planner.item(linked.id) {
          HStack {
            Button {
              planner.toggle(linked.id)
            } label: {
              Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
            }.buttonStyle(.plain)
            Button(task.title) { planner.show(task) }.buttonStyle(.link).lineLimit(2)
          }
        }
      }
    case .blocked:
      if step.op == .wait { Button("人工结束跟踪…") { bypass = true } }
    case .running: ProgressView().controlSize(.small)
    case .paused: Text("保留已完成的步骤，继续后从这里推进。").font(.callout)
    default: EmptyView()
    }
    }
  }
}
