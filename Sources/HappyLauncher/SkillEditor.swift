import SwiftUI

struct SkillEditor: View {
  @ObservedObject var library: SkillLibrary
  let editing: UUID?
  @State var card: SkillCard
  var done: (SavedSkill) -> Void
  @State private var notice = ""
  private var catalog: [EngineGrant] {
    library.model.engine.catalog + [EngineGrant(SkillRecipe.recap), EngineGrant(card.recipe.focus)]
  }
  private func add(_ other: SkillRecipe) {
    do {
      try card.recipe.append(other)
      notice = ""
    } catch { notice = error.localizedDescription }
  }
  private func button(_ g: EngineGrant) -> some View {
    Button(g.tool.name) { card.recipe.nodes.append(SkillNode(g)) }.disabled(
      card.recipe.nodes.contains { $0.id == g.id })
  }
  private var additions: some View {
    HStack {
      Menu("添加工具") {
        ForEach(catalog.filter { $0.id.hasPrefix("core.") }) { g in button(g) }
        ForEach(LinkFamily.allCases, id: \.self) { family in
          Menu(family.rawValue) {
            ForEach(catalog.filter { $0.link?.action.family == family }) { g in button(g) }
          }
        }
        Menu("已启用的插件") { ForEach(catalog.filter { $0.revision != nil }) { g in button(g) } }
      }.fixedSize()
      Menu("处理材料") {
        ForEach(library.model.handoff.flows) { flow in
          if let prep = SkillPrep(flow) { Button(flow.name) { card.recipe.prep = prep } }
        }
      }.fixedSize().disabled(card.recipe.prep != nil)
      Menu("组合技能") {
        ForEach(library.items.filter { $0.id != editing }) { item in
          Button(item.card.name) { add(item.card.recipe) }
        }
        Divider()
        ForEach(SkillCard.templates, id: \.name) { item in
          Button("模板 · " + item.name) { add(item.recipe) }
        }
      }.fixedSize()
      Spacer()
      Text("\(card.recipe.count) / 12 步").foregroundStyle(.secondary)
    }
  }
  private var material: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("先处理接力盘选中项", systemImage: "tray.full").fontWeight(.medium)
        Spacer()
        Button("移除") { card.recipe.prep = nil }.buttonStyle(.link)
      }
      if let prep = card.recipe.prep {
        ForEach(prep.actions.indices, id: \.self) { i in
          HStack {
            Text("\(i+1) · " + prep.actions[i].step.title)
            Spacer()
            Button {
              card.recipe.prep?.actions.swapAt(i, i - 1)
            } label: {
              Image(systemName: "arrow.up")
            }.disabled(i == 0)
            Button {
              card.recipe.prep?.actions.remove(at: i)
            } label: {
              Image(systemName: "minus.circle")
            }.disabled(prep.actions.count == 1)
          }
        }
        HStack {
          Menu("追加处理") {
            ForEach(HandoffOp.allCases.filter { $0 != .text }, id: \.self) { op in
              Button(op.rawValue) { card.recipe.prep?.actions.append(.init(op: op)) }
            }
            Menu("文本转换") {
              ForEach(TextOperation.allCases.filter { !$0.replaces }, id: \.self) { rule in
                Button(rule.rawValue) {
                  card.recipe.prep?.actions.append(.init(op: .text, rule: rule))
                }
              }
            }
          }.fixedSize().disabled(prep.actions.count >= 16)
          Picker(
            "去向",
            selection: Binding(
              get: { card.recipe.prep?.destination ?? .tray },
              set: { card.recipe.prep?.destination = $0 })
          ) {
            ForEach(
              HandoffDestination.allCases.filter { ![.device, .command, .batch].contains($0) },
              id: \.self
            ) { v in Text(v.rawValue).tag(v) }
          }.fixedSize()
        }
      }
    }.padding(12).background(Color.launcherAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
  }
  private func candidates(_ g: EngineGrant, _ key: String) -> [String] {
    var tools = card.recipe.prep.map { [$0.tool] } ?? []
    for node in card.recipe.nodes.prefix(while: { $0.id != g.id }) {
      if let prior = catalog.first(where: { $0.id == node.id }) { tools.append(prior.tool) }
    }
    return ["input." + key]
      + tools.flatMap { value in
        value.outputs.keys.sorted().filter { value.outputs[$0] == g.tool.inputs[key] }.map {
          value.id + "." + $0
        }
      }
  }
  @ViewBuilder private func row(_ binding: Binding<SkillNode>, index: Int) -> some View {
    let node = binding.wrappedValue
    let g = catalog.first(where: { $0.id == node.id })
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(g?.tool.name ?? node.id).fontWeight(.semibold)
        Text(node.id).font(.caption.monospaced()).foregroundStyle(.secondary)
        Spacer()
        Button {
          card.recipe.nodes.swapAt(index, index - 1)
        } label: {
          Image(systemName: "arrow.up")
        }.disabled(index == 0)
        Button {
          card.recipe.nodes.swapAt(index, index + 1)
        } label: {
          Image(systemName: "arrow.down")
        }.disabled(index + 1 == card.recipe.nodes.count)
        Button {
          if node.id == "core.focus" { card.recipe.minutes = nil }
          card.recipe.nodes.remove(at: index)
        } label: {
          Image(systemName: "trash")
        }
      }
      if let g {
        if g.digest != node.digest {
          Button("确认改用本机已启用的插件版本") { binding.wrappedValue = SkillNode(g) }
        }
        if node.id == "core.focus" {
          Stepper(
            "专注 \(card.recipe.minutes ?? 25) 分钟",
            value: Binding(get: { card.recipe.minutes ?? 25 }, set: { card.recipe.minutes = $0 }),
            in: 1...180)
        }
        if let action = g.link?.action, action.needsFile || [.visit, .document].contains(action) {
          Toggle(
            action.needsFile ? "从 Finder 读取单选路径" : "从浏览器读取当前地址",
            isOn: Binding(
              get: { node.upstream == true },
              set: { v in
                binding.wrappedValue.upstream = v ? true : nil
                binding.wrappedValue.sources = nil
              }))
        }
        ForEach(g.tool.inputs.keys.sorted(), id: \.self) { key in
          let choices = candidates(g, key)
          let current = node.sources?[key] ?? ""
          Picker(
            key + " · " + (g.tool.inputs[key]?.rawValue ?? ""),
            selection: Binding(
              get: { current },
              set: { v in
                var dict = binding.wrappedValue.sources ?? [:]
                dict[key] = v.isEmpty ? nil : v
                binding.wrappedValue.sources = dict.isEmpty ? nil : dict
              })
          ) {
            Text("自动匹配同名字段").tag("")
            ForEach(choices, id: \.self) { source in Text(source).tag(source) }
            if !current.isEmpty && !choices.contains(current) { Text(current).tag(current) }
          }
        }
        HStack {
          Text("输出 " + g.tool.outputs.keys.sorted().joined(separator: " · ")).font(.caption)
            .foregroundStyle(.secondary).lineLimit(2)
          Spacer()
          VoiceTextField(
            "条件，如 hasTasks 或 !done",
            text: Binding(
              get: { node.condition ?? "" },
              set: { v in binding.wrappedValue.condition = v.isEmpty ? nil : v })
          ).frame(width: 224)
        }
      } else {
        Text("找不到此工具。启用对应插件或移除此步骤。").foregroundStyle(.orange)
      }
    }.padding(12).launcherCard(radius: 11)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        VoiceTextField("技能名称", text: $card.name).frame(width: 264)
        VoiceTextField("场景关键词，用空格分隔", text: $card.keywords)
      }.controlSize(.large)
      additions
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if card.recipe.prep != nil { material }
          ForEach($card.recipe.nodes) { $node in
            if let i = card.recipe.nodes.firstIndex(where: { $0.id == node.id }) {
              row($node, index: i)
            }
          }
          if card.recipe.count == 0 {
            Text("添加一个工具，或从已有技能组合。相同设置的重复工具仅保留一次。").foregroundStyle(.secondary).padding(20)
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
      }
      HStack {
        Text(notice.isEmpty ? "仅保存步骤与字段关系。运行时再选择目标、填写参数。" : notice).font(.callout).foregroundStyle(
          notice.isEmpty ? Color.secondary : .orange)
        Spacer()
        Button("保存技能") {
          do { done(try library.save(card, editing: editing)) } catch {
            notice = error.localizedDescription
          }
        }.buttonStyle(LauncherActionStyle()).controlSize(.large)
      }
    }.textFieldStyle(.roundedBorder)
  }
}

struct SkillLaunch: View {
  @ObservedObject var library: SkillLibrary
  let card: SkillCard
  var project:KnowledgeProject? = nil
  var source:KnowledgeHit? = nil
  var close: () -> Void
  @State private var grants = [EngineGrant]()
  @State private var schema = EngineSchema()
  @State private var raw = [String: String]()
  @State private var preview: EngineRun?
  @State private var notice = ""
  private var model: LauncherModel { library.model }
  private func review() throws {
    var data = EngineData()
    for (key, type) in schema {
      let value = raw[key] ?? ""
      switch type {
      case .string:
        guard !value.leTrim.isEmpty else { throw WorkspaceError.message("请填写 " + key) }
        data[key] = .string(value)
      case .integer:
        guard let n = Int(value.leTrim) else { throw WorkspaceError.message(key + " 需要整数。") }
        data[key] = .integer(n)
      case .boolean:
        guard let b = Bool(value.leTrim.lowercased()) else {
          throw WorkspaceError.message(key + " 需要 true 或 false。")
        }
        data[key] = .boolean(b)
      case .strings:
        data[key] = .strings(value.components(separatedBy: .newlines).filter { !$0.isEmpty })
      }
    }
    var run = EngineRun(grants: grants, seed: data, limit: 12, skill: card.recipe)
    run.materialFingerprint = try card.recipe.prep?.snapshot(model.handoff.selection)
    run.project=project?.binding
    try model.engine.validate(run)
    preview = run
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if let p=project {
        Label("项目 · "+p.name+"   /   运行前请核对自动填入的目标",systemImage:"books.vertical").font(.callout).foregroundStyle(.secondary)
      }
      Label(card.name, systemImage: "play.circle.fill").font(.title2.bold()).foregroundStyle(Color.launcherAccent)
      ScrollView {
        VStack(alignment: .leading, spacing: 13) {
          if card.recipe.prep != nil {
            SkillMaterials(tray: model.handoff, locked: preview != nil)
          }
          if let preview {
            EngineScope(run: preview)
          } else {
            Text("每次使用新的输入。按步骤在本机执行，写入和脚本仍需你逐次确认。").foregroundStyle(.secondary)
            ForEach(schema.keys.sorted(), id: \.self) { key in
              Text(key + " · " + (schema[key]?.rawValue ?? "")).font(.headline)
              if let source, schema[key] == .string {
                Button("使用检索片段 · "+String(source.title.prefix(30))){raw[key]=source.excerpt.isEmpty ? source.title:source.excerpt}
              }
              VoiceTextField(
                schema[key] == .strings ? "每行一项" : "输入本次使用的值",
                text: Binding(get: { raw[key] ?? "" }, set: { raw[key] = $0 }), axis: .vertical
              ).lineLimit(1...5).textFieldStyle(.roundedBorder)
            }
            ForEach($grants) { $g in
              VStack(alignment: .leading, spacing: 7) {
                HStack {
                  Text(g.tool.name).fontWeight(.medium)
                  Spacer()
                  Text(g.tool.confirmation ? "逐次确认" : "自动").foregroundStyle(
                    g.tool.confirmation ? Color.orange : Color.launcherAccent)
                }
                Text(g.tool.summary).foregroundStyle(.secondary)
                if let req = g.link {
                  LinkEditor(
                    hub: model.goals, stepID: UUID(), request: req, onEdit: { g.link = $0 })
                }
                if let cond = g.condition { Text("仅当 " + cond).font(.caption.monospaced()) }
                let refs = card.recipe.nodes.first(where: { $0.id == g.id })?.sources ?? [:]
                ForEach(refs.keys.sorted(), id: \.self) { key in
                  Text((refs[key] ?? "") + " → " + key).foregroundStyle(Color.launcherAccent).font(
                    .caption.monospaced())
                }
              }.padding(12).launcherCard(radius: 10)
            }
          }
        }.padding(3).frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        if preview != nil {
          Button("返回调整") {
            preview = nil
            notice = ""
          }
        }
        Text(notice).foregroundStyle(.orange).lineLimit(3)
        Spacer()
        Button(preview == nil ? "核对授权" : "授权并运行", systemImage: "play.fill") {
          do {
            notice = ""
            if let preview {
              if let p=project {
                  let live=try model.knowledge.project(p.id)
                  guard live.folder == p.folder,live.repo == p.repo,live.name==p.name,live.documents.map(\.url)==p.documents.map(\.url) else {throw WorkspaceError.message("项目关联已更改，请返回重新选择。")}
              }
              try model.engine.start((project.map{$0.name+" · "} ?? "")+"技能 · " + card.name, run: preview)
              close()
            } else {
              try review()
            }
          } catch { notice = error.localizedDescription }
        }.buttonStyle(LauncherActionStyle()).controlSize(.large).disabled(grants.isEmpty)
      }
    }.onAppear {
      do {
        try card.validate()
        let ready = try card.recipe.grants(model.engine.catalog)
        schema = try card.recipe.inputs(ready)
        grants = try project.map{try model.knowledge.prepare(ready,in:$0,hit:source)} ?? ready
      } catch { notice = error.localizedDescription }
    }
  }
}

struct SkillMaterials: View {
  @ObservedObject var tray: HandoffCenter
  let locked: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("接力盘 · 已选 \(tray.selection.count) 项", systemImage: "tray").font(.headline)
        Spacer()
        if !locked {
          Button("添加文件…") { tray.choose() }
          Button("仅选最新一项") { if let last = tray.items.last { tray.selected = [last.id] } }.disabled(
            tray.items.isEmpty)
        }
      }
      Text(locked ? "授权后选择或文件变化将停止交付。" : "勾选要处理的材料。这里的选择会同步到接力盘。").font(.caption).foregroundStyle(
        .secondary)
      ForEach(locked ? tray.selection : tray.items) { item in
        Toggle(
          isOn: Binding(
            get: { tray.selected.contains(item.id) },
            set: { flag in
              if flag { tray.selected.insert(item.id) } else { tray.selected.remove(item.id) }
            })
        ) {
          Text(verbatim: item.label + " · " + item.source + " · " + item.detail).lineLimit(2)
        }.disabled(locked)
      }
    }.padding(12).background(Color.launcherAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
  }
}
