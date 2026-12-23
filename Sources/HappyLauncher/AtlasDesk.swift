import SwiftUI

struct AtlasDesk: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  @State var tab = 0
  @State var prompt = ""
  var launch: (SkillCard, KnowledgeHit?) -> Void
  var refresh: () -> Void
  @State private var plan: AtlasPlan?
  @State private var source: KnowledgeHit?
  @State private var confirmed = false
  @State private var message = ""
  @State private var originalGuide = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label(project.name, systemImage: "square.stack.3d.up.fill").font(.headline).lineLimit(1)
        Spacer()
        Picker("", selection: $tab) {
          Text("知识问答").tag(0)
          Text("代码地图").tag(1)
          Text("经验迁移").tag(2)
          Text("时间线").tag(3)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
      }
      if let plan {
        preview(plan)
      } else {
        switch tab {
        case 1: AtlasCodeDesk(base: base, project: project, refresh: refresh)
        case 2: AtlasTransferDesk(base: base, project: project) { p in select(p, nil) }
        case 3: AtlasHistoryDesk(base: base, project: project)
        default:
          AtlasAsk(base: base, project: project, question: $prompt, select: select)
        }
      }
    }.onChange(of: tab) { _, _ in
      plan = nil
      message = ""
    }
  }
  private func select(_ value: AtlasPlan, _ hit: KnowledgeHit?) {
    plan = value
    source = hit
    originalGuide = project.guide
    confirmed = false
    message = ""
  }
  private func preview(_ item: AtlasPlan) -> some View {
    let ready = try? item.card.recipe.grants(base.model.engine.catalog)
    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        Button("返回", systemImage: "arrow.left") { plan = nil }
        Text(item.card.name).font(.title3.bold())
        Spacer()
        Text("目标 · " + project.name).foregroundStyle(Color.launcherAccent)
      }
      Text(item.rationale).foregroundStyle(.secondary)
      if item.sourceProject != nil {
        Text("仅迁移工具顺序与参数关系。路径、文档、材料、凭据和执行授权需按目标项目重新核对。").foregroundStyle(.orange)
      }
      Text(item.policy).fontWeight(.medium)
      ScrollView {
        VStack(alignment: .leading, spacing: 9) {
          if !project.guide.isEmpty {
            Text(verbatim: project.guide).font(.callout).textSelection(.enabled).frame(
              maxWidth: .infinity, alignment: .leading
            ).padding(11).background(
              Color.launcherAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
          }
          ForEach(Array((ready ?? []).enumerated()), id: \.element.id) { index, g in
            HStack(alignment: .top, spacing: 12) {
              Text(String(format: "%02d", index + 1)).font(.body.monospaced().bold())
                .foregroundStyle(Color.launcherAccent)
              VStack(alignment: .leading, spacing: 5) {
                Text(g.tool.name).fontWeight(.semibold)
                Text(g.tool.summary).font(.callout).foregroundStyle(.secondary)
                if let cond = g.condition { Text("条件 · " + cond).font(.caption) }
              }
              Spacer()
              Text(g.tool.confirmation ? "逐次确认" : "自动读取 / 计算").font(.caption).foregroundStyle(
                .secondary)
            }.padding(10).launcherCard(radius: 11)
          }
        }.padding(3)
      }
      if !message.isEmpty { Text(message).foregroundStyle(.orange) }
      HStack {
        Toggle("已核对项目约定与步骤", isOn: $confirmed)
        Spacer()
        Button("配置并核对授权", systemImage: "arrow.right") {
          do {
            let live = try base.project(project.id)
            guard live.guide == originalGuide else {
              throw WorkspaceError.message("约定已变化，请返回重新规划。")
            }
            if item.sourceProject != nil {
              guard let id = item.sourceProject, let job = item.job,
                let proposal = base.experiences(from: id, to: live.id, filter: "").first(where: {
                  $0.job == job
                }),
                try base.transfer(proposal, to: live.id).card.recipe == item.card.recipe
              else { throw WorkspaceError.message("原经验已变化，请重新选择。") }
            }
            launch(item.card, source)
          } catch { message = error.localizedDescription }
        }.disabled(!confirmed || ready == nil).buttonStyle(LauncherActionStyle()).controlSize(
          .large)
      }
    }
  }
}

struct AtlasAsk: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  @Binding var question: String
  var select: (AtlasPlan, KnowledgeHit?) -> Void
  @State private var result: AtlasResult?
  @State private var plans = [AtlasPlan]()
  @State private var claims = [AtlasClaim]()
  @State private var loading = false
  @State private var sending = false
  @State private var error = ""
  @State private var packet: AtlasPacket?
  @State private var task: Task<Void, Never>?
  @State private var selected = 0
  @State private var responseID = UUID()
  @State private var asked = ""
  private func clear() {
    task?.cancel()
    responseID = UUID()
    result = nil
    packet = nil
    claims = []
    plans = []
    error = ""
    selected = 0
    loading = false
    sending = false
  }
  private func choose(_ index: Int) {
    guard let result, result.passages.indices.contains(index) else { return }
    selected = index
    var ordered = result.passages
    ordered.insert(ordered.remove(at: index), at: 0)
    plans = base.plans(project, question: asked, passages: ordered)
  }
  private func search() {
    clear()
    let current = question.leTrim
    let token = responseID
    guard !current.isEmpty, current.count <= 600 else {
      error = "请填写 1–600 字的问题。"
      return
    }
    asked = current
    loading = true
    task = Task {
      do {
        let answer = try await base.ask(project.id, current)
        guard !Task.isCancelled, responseID == token else { return }
        result = answer
        plans = base.plans(
          try base.project(project.id), question: current, passages: answer.passages)
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
      if token == responseID { loading = false }
    }
  }
  private func send(_ value: AtlasPacket) {
    guard !value.model.isEmpty, base.model.memory.archive.modelID == value.model else {
      error = "请先在「记忆与模型」设置 OpenAI 模型与密钥。"
      return
    }
    packet = nil
    error = ""
    sending = true
    let token = responseID
    task = Task {
      do {
        let response = try await value.send()
        guard responseID == token, !Task.isCancelled else { return }
        claims = response
        if response.isEmpty { error = "模型认为资料不足，保留本机结果。" }
      } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
      if responseID == token { sending = false }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let packet {
        Label("本次发给 api.openai.com 的问题和片段", systemImage: "checkmark.shield").font(.headline)
        Text("模型 · " + packet.model + "。内容可能包含代码或内部资料。确认后仅本次联网，可能产生 API 费用。").foregroundStyle(
          .orange)
        ScrollView {
          Text(verbatim: packet.input).font(.callout.monospaced()).textSelection(.enabled).frame(
            maxWidth: .infinity, alignment: .leading
          ).padding(12)
        }.launcherCard(radius: 12)
        HStack {
          Button("取消") { self.packet = nil }
          Spacer()
          Button("授权本次联网回答") { send(packet) }.buttonStyle(LauncherActionStyle())
        }
      } else {
        VStack(alignment: .leading, spacing: 10) {
          VoiceTextField("问项目资料、历史方案或代码，例如「发布前需要核对什么？」", text: $question, axis: .vertical)
            .textFieldStyle(.plain).lineLimit(2...3).font(.title3).onSubmit { search() }
          HStack {
            Text(result?.label ?? "本机检索 · 只使用当前项目").foregroundStyle(Color.primary.opacity(0.8))
              .font(.callout)
            Spacer()
            if loading || sending {
              ProgressView().controlSize(.small)
              Button("停止") { clear() }
            }
            if let result, !result.passages.isEmpty {
              Button("联网回答预览…") {
                packet = AtlasPacket(
                  model: base.model.memory.archive.modelID, question: asked,
                  passages: result.passages)
              }.disabled(sending)
            }
            Button("检索并规划", systemImage: "sparkles") { search() }.buttonStyle(LauncherActionStyle())
          }
        }.padding(15).launcherPanel(radius: 15)
        if let result {
          HStack(alignment: .top, spacing: 14) {
            ScrollView {
              VStack(alignment: .leading, spacing: 10) {
                if claims.isEmpty {
                  Label("本机原文摘录 · \(result.passages.count) 个来源", systemImage: "text.quote").font(
                    .headline)
                } else {
                  Label("模型回答 · 点击核对引文", systemImage: "sparkles").font(.headline)
                  ForEach(Array(claims.enumerated()), id: \.offset) { _, claim in
                    Button {
                      choose(claim.source - 1)
                    } label: {
                      Text(verbatim: "[\(claim.source)] " + claim.answer).multilineTextAlignment(
                        .leading)
                    }.buttonStyle(.plain)
                    Text(verbatim: claim.quote).font(.callout).foregroundStyle(.secondary)
                      .textSelection(.enabled)
                  }
                  Divider()
                }
                if result.passages.isEmpty {
                  Text("没有足够的项目证据。试试更具体的问题，或在知识库中刷新来源。").foregroundStyle(.secondary)
                }
                ForEach(Array(result.passages.enumerated()), id: \.offset) { i, passage in
                  VStack(alignment: .leading, spacing: 6) {
                    Button {
                      choose(i)
                    } label: {
                      HStack {
                        Image(systemName: selected == i ? "checkmark.circle.fill" : "circle")
                        Text(verbatim: "[\(i+1)] " + passage.location).lineLimit(2)
                        Spacer()
                      }.foregroundStyle(Color.launcherAccent)
                    }.buttonStyle(.plain)
                    Text(verbatim: passage.quote).textSelection(.enabled).font(.callout).fixedSize(
                      horizontal: false, vertical: true)
                  }.padding(11).background(
                    selected == i
                      ? Color.launcherAccent.opacity(0.09) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 10))
                }
              }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
            }
            Divider()
            planList(result).frame(width: 255)
          }
        } else {
          VStack(alignment: .leading, spacing: 14) {
            Text("从一个问题开始").font(.headline)
            ForEach(["发布前需要核对什么？", "上次是怎么解决资源数量不一致的？", "如何缩短应用打开时的等待？"], id: \.self) { q in
              Button(q, systemImage: "arrow.up.left") {
                question = q
                search()
              }.buttonStyle(.link)
            }
            Text("选择原文旁的圆圈可切换本次参考资料。规划只准备步骤，运行前单独核对目标和授权。").foregroundStyle(.secondary)
          }.padding(14)
          Spacer()
        }
      }
      if !error.isEmpty { Text(error).foregroundStyle(.orange).lineLimit(3) }
    }.onAppear { if !question.leTrim.isEmpty { search() } }
      .onChange(of: question) { _, value in if asked != value.leTrim { clear() } }
      .onChange(of: project.scan?.date) { _, _ in clear() }
      .onDisappear { task?.cancel() }
  }
  private func planList(_ result: AtlasResult) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 11) {
        Label("执行建议", systemImage: "list.number").font(.headline)
        if !project.guide.isEmpty {
          Text(verbatim: "项目约定 · " + String(project.guide.prefix(100))).font(.callout)
            .foregroundStyle(.secondary)
        }
        ForEach(plans.prefix(4)) { p in
          VStack(alignment: .leading, spacing: 7) {
            Text(p.card.name).fontWeight(.semibold).lineLimit(2)
            Text(p.rationale).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Text(base.model.skills.describe(p.card.recipe)).lineLimit(3).font(.callout)
            Button("查看计划") {
              var hit: KnowledgeHit?
              if result.passages.indices.contains(selected) {
                let s = result.passages[selected]
                hit = s.hit
                hit?.excerpt = s.quote
              }
              select(p, hit)
            }.controlSize(.small)
          }.padding(11).frame(maxWidth: .infinity, alignment: .leading).launcherCard(radius: 10)
        }
        if plans.isEmpty { Text("未匹配可运行的工具，请核对仓库、技能依赖和项目约定。").font(.callout) }
      }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
    }
  }
}
