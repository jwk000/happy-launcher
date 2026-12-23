import SwiftUI

struct LeMindButton: View {
  @ObservedObject var center: XiaoLe
  var compact = false
  @State private var visible = false
  var body: some View {
    Button {
      visible = true
    } label: {
      if compact {
        Image(systemName: "brain.head.profile")
      } else {
        Label("小乐设置", systemImage: "gearshape")
      }
    }.help("管理本机记忆、主动建议和大模型")
      .disabled(center.active)
      .sheet(isPresented: $visible) {
        LeMindView(memory: center.model.memory)
      }
  }
}

struct LeMindView: View {
  @ObservedObject var memory: LeMemory
  @Environment(\.dismiss) private var dismiss
  @State var page = 0
  @State private var editing: UUID?
  @State private var fact = ""
  @State private var deleting = false
  @State private var modelName = ""
  @State private var token = ""
  @State private var notice = ""
  @State private var removing = false
  @State private var space = ""
  private var p: LeProfile { memory.profile }
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Label("小乐设置 · 记忆与模型", systemImage: "brain.head.profile").font(.title2.bold())
        Spacer()
        Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      Picker("", selection: $page) {
        Text("工作记忆").tag(0)
        Text("操作习惯").tag(1)
        Text("大模型").tag(2)
      }.pickerStyle(.segmented).labelsHidden()
      ScrollView {
        VStack(alignment: .leading, spacing: 15) {
          if page != 2 {
            HStack {
              Label(memory.model.store.activeWorkspace.name, systemImage: "square.grid.2x2")
              Spacer()
              Text("\(p.facts.count) 条手记 · \(p.sampleCount) 次操作").foregroundStyle(.secondary)
            }.font(.callout)
          }
          if page == 0 { facts } else if page == 1 { habits } else { cloud }
        }.padding(3).frame(maxWidth: .infinity, alignment: .leading)
      }
      if !memory.error.isEmpty { Text(memory.error).foregroundStyle(.orange) }
      if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
      if page != 2 {
        Divider()
        HStack {
          Label("仅保存在本机，不参与工作空间同步", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
          Spacer()
          Button("清空此空间记忆…", role: .destructive) { deleting = true }
        }
      }
    }.padding(24).frame(width: 570, height: 544).launcherPresentation()
      .onAppear {
        modelName = memory.archive.modelID
        space = memory.space
      }
      .onChange(of: page) { _, _ in notice = "" }
      .onReceive(memory.model.store.objectWillChange) { _ in
        Task { @MainActor in if !space.isEmpty && space != memory.space { dismiss() } }
      }
      .confirmationDialog("清空手记、专注偏好、习惯和隐藏记录？原有待办、现场和工作流会保留。", isPresented: $deleting) {
        Button("清空记忆", role: .destructive) {
          memory.clear()
          fact = ""
          editing = nil
          notice = ""
        }
      }
      .confirmationDialog("删除本机保存的 OpenAI API 密钥？", isPresented: $removing) {
        Button("删除密钥", role: .destructive) {
          do {
            try LeCredential.remove()
            token = ""
            notice = "已移除密钥。"
          } catch { notice = error.localizedDescription }
        }
      }
  }
  private var facts: some View {
    Group {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Label("每轮专注", systemImage: "timer").font(.headline)
          Spacer()
          Stepper(
            "\(memory.focusLength(Date())) 分钟",
            value: Binding(
              get: { memory.focusLength(Date()) }, set: { n in memory.update { $0.preferred = n } }),
            in: 1...180)
          if p.preferred != nil { Button("自动") { memory.update { $0.preferred = nil } } }
        }
        Text(p.preferred == nil ? "自动参考常用时长，样本不足时采用日程页设置。" : "已固定时长。说「记住我习惯专注四十分钟」也能修改。").font(
          .callout
        ).foregroundStyle(.secondary)
      }.padding(14).background(Color.launcherAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
      Text("我希望小乐记住").font(.headline)
      Text("手记可搜索，也可以在大模型规划时作为参考。请勿写入密钥或密码。").font(.callout).foregroundStyle(.secondary)
      HStack {
        VoiceTextField("例如，版本验收先核对配置，再比对截图", text: $fact, axis: .vertical).lineLimit(1...4)
          .textFieldStyle(.roundedBorder)
        if editing != nil {
          Button("取消") {
            editing = nil
            fact = ""
          }
        }
        Button(editing == nil ? "记住" : "保存") {
          do {
            try memory.remember(fact, id: editing)
            editing = nil
            fact = ""
            notice = ""
          } catch { notice = error.localizedDescription }
        }.disabled(fact.leTrim.isEmpty).buttonStyle(LauncherActionStyle())
      }
      ForEach(p.facts) { value in
        Divider()
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text(value.text).textSelection(.enabled)
            Text(value.date.formatted()).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Button("编辑") {
            fact = value.text
            editing = value.id
          }
          Button("忘记") {
            memory.update { $0.facts.removeAll { $0.id == value.id } }
            if editing == value.id {
              editing = nil
              fact = ""
            }
          }
        }
      }
    }
  }
  private var habits: some View {
    Group {
      Toggle(
        "学习已完成的操作",
        isOn: Binding(get: { p.learning }, set: { v in memory.update { $0.learning = v } }))
      Toggle(
        "主动建议 · 小乐、悬浮球和开始屏幕",
        isOn: Binding(get: { p.proactive }, set: { v in memory.update { $0.proactive = v } }))
      Text("保留近 90 天的步骤、字段关系、时间、时长与入口标识。技能中心在相同流程成功 2 次后建议保存，其他习惯通常需要 3 次。专注时暂停建议，暂停学习保留已有记录。").font(.callout)
        .foregroundStyle(.secondary)
      if !p.hidden.isEmpty {
        Button("恢复隐藏的建议（\(p.hidden.count)）") { memory.update { $0.hidden = [:] } }
      }
      ForEach(p.patterns ?? [],id:\.recipe.key){pattern in
        Divider()
        HStack{
          VStack(alignment:.leading,spacing:4){
            Text(memory.model.skills.describe(pattern.recipe)).fontWeight(.medium).lineLimit(2)
            Text("成功 \(pattern.samples.count) 次 · 最近 "+(pattern.samples.last?.formatted() ?? "")).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Button("忘记"){memory.update{$0.patterns?.removeAll{$0.recipe==pattern.recipe}}}
        }
      }
      if p.habits.isEmpty && (p.patterns ?? []).isEmpty {
        Label("试着用接力盘连续几次整理不同的清单。", systemImage: "sparkles").foregroundStyle(Color.launcherAccent)
      }
      ForEach(p.habits) { h in
        Divider()
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text(memory.label(h)).fontWeight(.medium)
            HStack {
              ForEach(0..<3, id: \.self) { i in
                Capsule().fill(i < h.samples.count ? Color.launcherAccent : Color.secondary.opacity(0.15))
                  .frame(width: 18, height: 5)
              }
              Text("\(h.samples.count) 次 · 最近 " + (h.samples.last?.formatted() ?? "")).font(
                .caption
              ).foregroundStyle(.secondary)
            }
          }
          Spacer()
          if let flow = h.flow {
            Button("另存") {
              dismiss()
              memory.model.assistant.editFlow(flow)
            }
          }
          Button("忘记") { memory.forget(h.id) }
        }
      }
    }
  }
  private var cloud: some View {
    Group {
      Label("OpenAI  ·  Responses API", systemImage: "sparkles").font(.headline)
      Text("可选。只有点击「大模型」并核对发送内容后，应用才会连接 api.openai.com。请填写支持结构化输出的模型 ID。API 可能产生费用。")
        .foregroundStyle(.secondary)
      VoiceTextField("模型 ID", text: $modelName).textFieldStyle(.roundedBorder)
      SecureField("OpenAI API 密钥 · 留空沿用已保存的密钥", text: $token).textFieldStyle(.roundedBorder)
      HStack {
        Button("保存设置") {
          do {
            let name = modelName.leTrim
            guard name.count <= 100,
              name.range(of: #"^[A-Za-z0-9._:-]+$"#, options: .regularExpression) != nil,
              !name.hasPrefix("sk-")
            else { throw WorkspaceError.message("请检查模型 ID，密钥只填写在密码框内。") }
            if !token.isEmpty {
              try LeCredential.save(token.leTrim)
              token = ""
            }
            if memory.setModel(name) { notice = "设置已保存。请在指令区点击「大模型」预览请求。" }
          } catch { notice = error.localizedDescription }
        }.buttonStyle(LauncherActionStyle())
        Button("停用模型") {
          if memory.setModel("") {
            modelName = ""
            token = ""
            notice = "已停用。密钥保留在钥匙串。"
          }
        }
        Spacer()
        Button("删除密钥…") { removing = true }
      }
      Divider()
      Label("密钥只存入本机钥匙串，模型设置共用于各工作空间。", systemImage: "key").font(.callout)
      Text("大模型可规划新增待办、日程、立即专注和工作流模板。回复需通过本地校验，不能直接运行命令、读取文件或发送材料。").foregroundStyle(.secondary)
    }
  }
}

struct LeSendView: View {
  @ObservedObject var center: XiaoLe
  @Environment(\.dismiss) private var dismiss
  @State private var facts = false
  @State private var tasks = false
  @State private var now = Date()
  var body: some View {
    let request = LeCloudRequest(center, facts: facts, tasks: tasks, now: now)
    VStack(alignment: .leading, spacing: 14) {
      Label("核对本次请求", systemImage: "sparkles").font(.title2.bold())
      Text("api.openai.com  ·  " + request.model).foregroundStyle(.secondary)
      Toggle("附带专注时长和最近 8 条手记", isOn: $facts)
      Toggle("附带前 10 项待办的标题、截止时间和重要标记", isOn: $tasks)
      ScrollView {
        Text(request.input).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          .lineSpacing(4).padding()
      }.launcherCard(radius: 12)
      Text("以上内容会随固定规划规则发送。请检查敏感信息，可能产生 API 费用。收到计划后仍需确认。").font(.callout).foregroundStyle(
        .secondary)
      HStack {
        Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("发送并规划") {
          dismiss()
          center.ask(request)
        }.buttonStyle(LauncherActionStyle())
          .disabled(request.prompt.isEmpty || request.prompt.count > 1200 || center.active)
      }
    }.padding(22).frame(width: 465, height: 455).launcherPresentation()
  }
}

struct LeHints: View {
  @ObservedObject var center: XiaoLe
  @ObservedObject var memory: LeMemory
  @ObservedObject var library:SkillLibrary
  @ObservedObject var planner: DayPlanner
  @ObservedObject var tray: HandoffCenter
  @ObservedObject var store: WorkspaceStore
  var compact: Bool
  var card: Bool
  init(_ center: XiaoLe, compact: Bool, card: Bool = false) {
    self.center = center
    self.compact = compact
    self.card = card
    library=center.model.skills
    memory = center.model.memory
    planner = center.model.planner
    tray = center.model.handoff
    store = center.model.store
  }
  var body: some View {
    TimelineView(.periodic(from: .now, by: 60)) { context in
      let values = memory.hints(context.date)
      let pick=library.picks(context.date,suggestions:true).first
      if (!values.isEmpty || pick != nil) && !center.active {
        VStack(alignment: .leading, spacing: 8) {
          if !card {
            Label("小乐建议", systemImage: "sparkles").font(.headline).foregroundStyle(Color.launcherAccent)
          }
          if let pick {
            HStack{
              SkillDoor(library:library,page:pick.saved==nil ? .edit(pick.card,nil):.run(pick.card)){
                HStack{
                  Image(systemName:"square.stack.3d.up.fill").foregroundStyle(Color.launcherAccent)
                  VStack(alignment:.leading,spacing:4) {
                    Text((pick.saved==nil ? "建议存为技能 · ":"运行技能 · ")+pick.card.name).fontWeight(.medium).lineLimit(1)
                    if !card {Text(pick.reason).font(.callout).foregroundStyle(.secondary).lineLimit(2)}
                  }
                  Spacer()
                  Image(systemName:"chevron.right").font(.caption)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
              if !card {
                Menu {
                  Button("明天再说"){memory.hide(pick.hintID,until:Calendar.current.dateInterval(of:.day,for:Date())!.end)}
                  Button("不再推荐这条"){memory.hide(pick.hintID,until:.distantFuture)}
                } label:{Image(systemName:"ellipsis")}.menuStyle(.borderlessButton).frame(width:32)
              }
            }.padding(card ? 3:12).background(Color.launcherAccent.opacity(0.09),in:RoundedRectangle(cornerRadius:12))
          }
          ForEach(values.prefix((compact ? 1 : 3)-(pick==nil ? 0:1))) { h in
            HStack(alignment: .center, spacing: 8) {
              Button {
                if card { center.model.desktop.show(.assistant) }
                center.preview(h)
              } label: {
                HStack {
                  Image(systemName: h.icon).foregroundStyle(Color.launcherAccent)
                  VStack(alignment: .leading, spacing: 5) {
                    Text(h.title).fontWeight(.semibold).lineLimit(1)
                    if !card {
                      Text(h.reason).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                  }
                  Spacer()
                  Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(Color.launcherAccent)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain).help(h.reason)
              if !card {
                Menu {
                  Button("明天再说") {
                    memory.hide(
                      h.id, until: Calendar.current.dateInterval(of: .day, for: Date())!.end)
                  }
                  Button("不再推荐这条") { memory.hide(h.id, until: .distantFuture) }
                } label: {
                  Image(systemName: "ellipsis")
                }.menuStyle(.borderlessButton).frame(width: 32)
              }
            }.padding(card ? 3 : 12).background(
              Color.launcherAccent.opacity(0.085), in: RoundedRectangle(cornerRadius: 12))
          }
        }
      } else if card {
        Button("规划接下来两小时") {
          center.model.desktop.show(.assistant)
          center.suggest("规划接下来两小时")
        }.buttonStyle(.plain)
      }
    }
  }
}
struct LeBallHint: View {
  @ObservedObject var memory: LeMemory
  @ObservedObject var activity: ActivityCenter
  var body: some View {
    TimelineView(.periodic(from: .now, by: 60)) { context in
      if !memory.hints(context.date).isEmpty || !memory.model.skills.picks(context.date,suggestions:true).isEmpty {
        Image(systemName: "sparkles").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.onLauncherAccent)
          .frame(width: 22, height: 22).background(Color.launcherAccent, in: Circle()).offset(x: 22, y: 21)
      }
    }
  }
}
