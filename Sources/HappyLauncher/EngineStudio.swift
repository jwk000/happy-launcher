import SwiftUI
import UniformTypeIdentifiers

struct EngineButton: View {
  @ObservedObject var hub: GoalCenter
  @ObservedObject var center: XiaoLe
  @State private var open = false
  var body: some View {
    Button("智能执行", systemImage: "cpu") { open = true }.fixedSize().disabled(center.active)
      .sheet(isPresented: $open) {
        EngineStudio(
          host: hub.model.engine, library: hub.model.engine.library, objective: center.prompt)
      }
  }
}
struct EngineStudio: View {
  @ObservedObject var host: EngineHost
  @ObservedObject var library: PluginLibrary
  @State var objective: String
  @State var plugins = false
  @State private var cloud = false
  @State private var sharing = false
  @State private var budget = 8
  @State private var initial = "{}"
  @State private var selected = [EngineGrant]()
  @State private var search = ""
  @State private var warning = ""
  @State private var preview: EngineRun?
  @State private var space = ""
  @Environment(\.dismiss) private var dismiss
  private var catalog: [EngineGrant] {
    host.catalog.filter { search.isEmpty || $0.tool.name.leHas(search) || $0.id.leHas(search) }
  }
  private func demo() {
    objective = "查看今日待办，生成简报，有待办时交给接力盘"
    initial = "{}"
    cloud = false
    sharing = false
    search = ""
    selected = EngineTool.core.filter {
      ["core.today", "core.brief", "core.handoff"].contains($0.id)
    }.map(EngineGrant.init)
    selected[2].condition = "hasTasks"
  }
  private var releaseTools: [EngineGrant]? {
    let plugins = EnginePlugin.examples.prefix(2).compactMap { p in
      host.catalog.first { $0.id == p.id && $0.digest == p.fingerprint }
    }
    guard plugins.count == 2, let note = host.catalog.first(where: { $0.id == "core.note" }) else {
      return nil
    }
    return [EngineGrant(.git)] + plugins + [note]
  }
  private func fields(_ schema: EngineSchema) -> String {
    schema.isEmpty
      ? "无" : schema.keys.sorted().map { $0 + " · " + schema[$0]!.rawValue }.joined(separator: "，")
  }
  private func review() {
    do {
      guard !objective.leTrim.isEmpty, objective.count <= 1200 else {
        throw WorkspaceError.message("请填写 1–1200 字的目标。")
      }
      guard let seed = try? JSONDecoder().decode(EngineData.self, from: Data(initial.utf8)) else {
        throw WorkspaceError.message("初始数据需要 JSON 对象，值支持字符串、整数、布尔和字符串数组。")
      }
      let run = EngineRun(
        grants: selected, seed: seed, model: cloud ? host.model.memory.archive.modelID : nil,
        share: cloud && sharing, limit: budget)
      try host.validate(run)
      if cloud { _ = try EnginePrompt(goal: objective, run: run) }
      warning = ""
      preview = run
    } catch { warning = error.localizedDescription }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack {
        CompanionFace(headphones: false).frame(width: 36, height: 36)
        Text("小乐智能执行").font(.title2.bold())
        Spacer()
        if preview == nil {
          Picker("", selection: $plugins) {
            Text("执行目标").tag(false)
            Text("插件库 · \(library.tools.count)").tag(true)
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if plugins {
        PluginDesk(library: library)
      } else if let run = preview {
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            Label("授权范围 · 仅限本次任务", systemImage: "checkmark.shield").font(.headline)
            Text(objective).font(.title3)
            EngineScope(run: run)
            if run.model != nil, let packet = try? EnginePrompt(goal: objective, run: run) {
              DisclosureGroup("首轮发送内容") {
                Text(verbatim: packet.input).font(.caption.monospaced()).textSelection(.enabled)
              }
            }
          }.padding(5).frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack {
          Button("返回调整") { preview = nil }
          Spacer()
          Button(run.model == nil ? "授权并开始" : "授权并联网执行", systemImage: "play.fill") {
            do {
              guard space == host.hub.space else { throw WorkspaceError.message("工作空间已切换，请重新创建。") }
              try host.start(objective, run: run)
              dismiss()
            } catch { warning = error.localizedDescription }
          }.buttonStyle(LauncherActionStyle()).controlSize(.large)
        }
      } else {
        composer
      }
      if !plugins && !warning.isEmpty {
        Text(warning).font(.callout).foregroundStyle(.orange).lineLimit(3)
      }
    }.padding(20).frame(width: 660, height: 575)
      .onAppear { space = host.hub.space }
      .launcherPresentation()
  }
  private var composer: some View {
    Group {
      VStack(alignment: .leading, spacing: 10) {
        VoiceTextField("描述目标，或载入今日简报试跑", text: $objective, axis: .vertical)
          .lineLimit(2...3).textFieldStyle(.plain).font(.title3)
        HStack {
          Picker("", selection: $cloud) {
            Text("本机规则").tag(false)
            Text("OpenAI 调度").tag(true)
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
          Stepper("最多 \(budget) 轮", value: $budget, in: 1...12).fixedSize()
          Spacer()
          if let sequence = releaseTools {
            Button("发布核对") {
              selected = sequence
              objective = "检查仓库，判断发布风险，整理交付摘要并存入便签"
              initial = "{}"
              cloud = false
              sharing = false
              search = ""
              warning = ""
            }
          }
          Button("载入今日简报", systemImage: "sparkles") {
            demo()
            warning = ""
          }
        }
      }.padding(14).launcherPanel(radius: 15)
      HStack(alignment: .top, spacing: 15) {
        VStack(alignment: .leading, spacing: 10) {
          ListFilter("搜索工具", text: $search)
          ScrollView {
            VStack(alignment: .leading, spacing: 5) {
              ForEach(catalog) { g in
                let i = selected.firstIndex(where: { $0.id == g.id })
                Button {
                  if let i {
                    selected.remove(at: i)
                  } else if selected.count < 20 {
                    selected.append(g)
                  }
                } label: {
                  HStack {
                    Image(systemName: i == nil ? "circle" : "checkmark.circle.fill")
                      .foregroundStyle(i == nil ? Color.secondary : Color.launcherAccent)
                    Text(g.tool.name).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer()
                    if let i { Text("\(i+1)").font(.caption.monospacedDigit()) }
                  }.padding(8).background(
                    i == nil ? Color.clear : Color.launcherAccent.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 8)
                  ).contentShape(Rectangle())
                }.buttonStyle(.plain).help(g.tool.summary)
              }
            }
          }
        }.frame(width: 222)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            if cloud {
              let name = host.model.memory.archive.modelID
              Text(name.isEmpty ? "请先在「记忆与模型」设置 OpenAI。" : "模型 · " + name).foregroundStyle(
                name.isEmpty ? Color.orange : .primary)
              Toggle("允许发送初始值和后续结果字段值", isOn: $sharing)
              Text("按实际结果逐轮决策，可能产生 API 费用。").font(.caption).foregroundStyle(.secondary)
            } else {
              Text("本机按勾选顺序匹配同名字段和条件，不调用模型。").font(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup("初始数据 · JSON") {
              VoiceTextEditor(text: $initial).font(.body.monospaced()).frame(height: 64).padding(6).launcherCard(radius: 8)
            }
            if selected.isEmpty {
              Label("从左边选择工具，或到插件库添加自己的工具。", systemImage: "arrow.left.circle").foregroundStyle(
                .secondary)
            }
            ForEach($selected) { $g in
              VStack(alignment: .leading, spacing: 7) {
                HStack {
                  Text(g.tool.name).font(.headline)
                  Spacer()
                  Text(g.tool.confirmation ? "逐次确认" : "自动").font(.caption.bold()).foregroundStyle(
                    g.tool.confirmation ? Color.orange : Color.launcherAccent)
                }
                Text(g.tool.summary).font(.callout).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
                if let req = g.link {
                  if req.action.needsFile || [.visit, .document].contains(req.action) {
                    Toggle(
                      req.action.needsFile ? "使用 Finder 单选路径" : "使用当前网页地址",
                      isOn: Binding(get: { g.link?.inputFrom != nil }, set: { g.useResult($0) }))
                  }
                  LinkEditor(hub: host.hub, stepID: UUID(), request: req, onEdit: { g.link = $0 })
                }
                Text("输入  " + fields(g.tool.inputs) + "\n输出  " + fields(g.tool.outputs)).font(
                  .caption
                ).foregroundStyle(.secondary)
                VoiceTextField(
                  "可选条件，例如 needsReview 或 !done",
                  text: Binding(get: { g.condition ?? "" }, set: { g.condition = $0 })
                ).textFieldStyle(.roundedBorder)
              }.padding(11).launcherCard(radius: 10)
            }
          }.padding(3).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      HStack {
        Label("已选 \(selected.count) 项 · 最多 20 项", systemImage: "lock").foregroundStyle(.secondary)
        Spacer()
        Button("核对授权", systemImage: "arrow.right") { review() }.disabled(
          selected.isEmpty || objective.leTrim.isEmpty
        ).buttonStyle(LauncherActionStyle()).controlSize(.large)
      }
    }
  }
}

struct EngineScope: View {
  let run: EngineRun
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text((run.model ?? "本机规则") + " · 最多 \(run.limit) 轮 · 每个工具限一次").fontWeight(.semibold)
      if run.model != nil {
        Text(
          "每轮向 api.openai.com 发送目标、已选工具标识与说明、条件、字段定义及执行状态。"
            + (run.share ? "也发送全部初始数据和结果字段值，可能包含敏感信息。" : "不发送初始值或结果字段值。") + "会产生 API 用量。"
        ).foregroundStyle(.orange)
      }
      Text("自动执行已授权的读取和业务规则。写入、脚本、打开应用、飞书及日历另行确认。执行记录仅在本机任务中保存。").foregroundStyle(.secondary)
      if let project = run.project {
        Label("项目 · "+project.name,systemImage:"books.vertical.fill").foregroundStyle(Color.launcherAccent)
        Text("今日待办和回顾限本项目。成功任务及其新建的便签、待办将关联到这里。").font(.callout)
      }
      if let answer = run.answer { Text("继续时会一并发送你上次的补充说明「" + answer + "」。") }
      if !run.seed.isEmpty { Text(verbatim: EngineJSON.show(run.seed)).font(.callout.monospaced()) }
      ForEach(run.grants) { g in
        Divider()
        HStack {
          Text(g.tool.name).fontWeight(.medium)
          Spacer()
          Text(g.tool.confirmation ? "需确认" : "自动").foregroundStyle(
            g.tool.confirmation ? Color.orange : Color.launcherAccent)
        }
        Text(g.tool.summary).font(.callout).foregroundStyle(.secondary)
        if let source = g.link?.inputFrom { Text("接收结果 · " + source.rawValue) }
        if let req = g.link, !req.target.isEmpty {
          Text(verbatim: req.target).textSelection(.enabled)
        }
        if let condition = g.condition, !condition.isEmpty {
          Text("条件 · " + condition).font(.callout)
        }
        if let digest = g.digest {
          Text("插件指纹 · " + String(digest.prefix(16))).font(.caption.monospaced())
        }
      }
    }
  }
}
