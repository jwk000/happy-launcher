import SwiftUI
import UniformTypeIdentifiers

enum SkillPage {
  case home
  case edit(SkillCard, UUID?)
  case run(SkillCard)
  case share(SkillCard)
}
struct SkillDoor<Label: View>: View {
  let library: SkillLibrary
  var page: SkillPage = .home
  var tab = 0
  @ViewBuilder var label: () -> Label
  @State private var opened = false
  var body: some View {
    Button {
      opened = true
    } label: {
      label()
    }
    .sheet(isPresented: $opened) {
      SkillDesk(
        library: library, memory: library.model.memory, plugins: library.model.engine.library,
        workspace: library.space, page: page, tab: tab)
    }
  }
}
struct SkillDesk: View {
  @ObservedObject var library: SkillLibrary
  @ObservedObject var memory: LeMemory
  @ObservedObject var plugins: PluginLibrary
  let workspace: String
  @State var page: SkillPage = .home
  @State var tab = 0
  @State private var selection: String?
  @State private var query = ""
  @State private var message = ""
  @State private var deleting: SavedSkill?
  @Environment(\.dismiss) private var dismiss
  private var model: LauncherModel { library.model }
  private func home() {
    page = .home
    message = ""
  }
  private func attempt(_ body: () throws -> Void) {
    message = ""
    do { try body() } catch { message = error.localizedDescription }
  }
  private func load() {
    let open = NSOpenPanel()
    open.allowedContentTypes = [.json]
    if open.runModal() == .OK, let file = open.url {
      attempt {
        guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536
        else { throw WorkspaceError.message("请使用 64 KiB 以内的技能 JSON。") }
        let card = try SkillCard.parse(Data(contentsOf: file))
        page = .edit(card, nil)
        message = "导入预览 · 请核对工具和数据来源，保存后才会加入技能库。"
      }
    }
  }
  private func export(_ card: SkillCard) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = card.name.replacingOccurrences(of: "/", with: "-") + ".skill.json"
    if panel.runModal() == .OK, let url = panel.url {
      attempt {
        try EngineJSON.encode(card, pretty: true).write(to: url, options: .atomic)
        home()
        message = "已导出 · " + url.lastPathComponent
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        CompanionFace(headphones: false).frame(width: 34, height: 34)
        Text("小乐技能中心").font(.title2.bold())
        Spacer()
        if case .home = page {
          Button("导入", systemImage: "square.and.arrow.down") { load() }
          Button("创建技能", systemImage: "plus") {
            message = ""
            page = .edit(.init(name: "", recipe: .init()), nil)
          }.buttonStyle(LauncherActionStyle())
        } else {
          Button("返回技能库", systemImage: "chevron.left") { home() }
        }
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if workspace != library.space {
        Text("工作空间已切换，请关闭后重新打开。")
        Spacer()
      } else {
        switch page {
        case .home: browse
        case .edit(let card, let id):
          SkillEditor(library: library, editing: id, card: card) { saved in
            tab = 0
            query = ""
            selection = saved.id.uuidString
            home()
            message = "已保存「" + saved.card.name + "」"
          }
        case .run(let card):
          SkillLaunch(library: library, card: card) { dismiss() }
        case .share(let card):
          Label("分享前检查名称、关键词和工具标识", systemImage: "checkmark.shield").font(.headline)
          Text("文件包含下方完整定义。不会导出任务、输入值、文件位置、授权凭据或插件代码。接收方需自行安装匹配的插件。").foregroundStyle(.secondary)
          ScrollView {
            Text(verbatim: EngineJSON.show(card)).textSelection(.enabled).font(
              .callout.monospaced()
            ).frame(maxWidth: .infinity, alignment: .leading).padding(12)
          }.launcherCard(radius: 12)
          HStack {
            Spacer()
            Button("导出技能文件…") { export(card) }.buttonStyle(LauncherActionStyle())
          }
        }
      }
      if !library.error.isEmpty || !message.isEmpty {
        Text(library.error.isEmpty ? message : library.error).font(.callout).foregroundStyle(
          .secondary
        ).lineLimit(2)
      }
    }.padding(20).frame(width: 740, height: 602).launcherPresentation()
      .onReceive(model.store.$data) { data in
        let active =
          data.workspaces.first(where: { $0.id == data.activeWorkspaceID })?.id
          ?? data.workspaces.first?.id
        if active != workspace { dismiss() }
      }
      .confirmationDialog(
        "删除这项技能？已运行的任务和执行记录会保留。",
        isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
        presenting: deleting
      ) { item in
        Button("删除技能", role: .destructive) {
          attempt {
            try library.remove(item.id)
            selection = nil
          }
        }
      }
  }
  func list(_ suggestions: [SkillPick]) -> [SkillPick] {
    let entries: [SkillPick]
    switch tab {
    case 1: entries = suggestions.filter { $0.saved == nil }
    case 2: entries = SkillCard.templates.map { .init(card: $0, reason: "内置模板 · 可以按需调整") }
    default:
      entries = library.items.map { item in
        .init(
          card: item.card,
          reason: suggestions.first(where: { $0.saved == item.id })?.reason
            ?? (item.pinned ? "已置顶" : "本地技能"), saved: item.id)
      }
    }
    return entries.filter {
      query.isEmpty
        || ($0.card.name + $0.card.keywords + library.describe($0.card.recipe)).leHas(query)
    }
  }
  private var browse: some View {
    let suggestions = library.picks()
    let values = list(suggestions)
    let chosen = values.first(where: { $0.id == selection }) ?? values.first
    let highlight = memory.profile.proactive ? library.picks(suggestions: true).first : nil
    return VStack(spacing: 14) {
      HStack(spacing: 14) {
        Image(systemName: highlight == nil ? "square.stack.3d.up.fill" : "sparkles").font(
          .system(size: 25)
        ).frame(width: 48, height: 48).background(
          Color.launcherAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
        VStack(alignment: .leading, spacing: 6) {
          Text(
            highlight.map { ($0.saved == nil ? "建议保存 · " : "此刻推荐 · ") + $0.card.name }
              ?? "把做过的事，变成下次的一步"
          ).font(.title3.bold()).lineLimit(1)
          Text(highlight?.reason ?? "从成功任务或接力盘流程提取步骤，每次运行再核对输入。").font(.callout).foregroundStyle(
            Color.primary.opacity(0.80)
          ).lineLimit(2)
        }
        Spacer()
        if let h = highlight {
          Button(h.saved == nil ? "查看步骤" : "准备运行") {
            message = ""
            page = h.saved == nil ? .edit(h.card, nil) : .run(h.card)
          }
        } else {
          Button("浏览模板") {
            tab = 2
            selection = nil
            query = ""
          }
        }
      }.padding(16).launcherPanel(radius: 15)
      HStack(alignment: .top, spacing: 16) {
        VStack(spacing: 10) {
          Picker("", selection: $tab) {
            Text("我的 \(library.items.count)").tag(0)
            Text("学到的 \(suggestions.filter{$0.saved==nil}.count)").tag(1)
            Text("模板").tag(2)
          }.pickerStyle(.segmented).labelsHidden()
          ListFilter("搜索名称、关键词或工具", text: $query)
          ScrollView {
            VStack(spacing: 7) {
              ForEach(values) { item in
                Button {
                  selection = item.id
                  message = ""
                } label: {
                  VStack(alignment: .leading, spacing: 6) {
                    HStack {
                      Image(
                        systemName: item.card.recipe.prep == nil
                          ? "point.3.connected.trianglepath.dotted" : "tray.2"
                      ).foregroundStyle(Color.launcherAccent)
                      Text(item.card.name).fontWeight(.medium).lineLimit(1)
                      Spacer()
                      if library.items.contains(where: { $0.id == item.saved && $0.pinned }) {
                        Image(systemName: "pin.fill").foregroundStyle(Color.launcherAccent)
                      }
                    }
                    Text("\(item.card.recipe.count) 步 · " + item.reason).font(.caption).lineLimit(1)
                      .foregroundStyle(.secondary)
                  }.padding(11).background(
                    chosen?.id == item.id ? Color.launcherAccent.opacity(0.14) : Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 11)
                  ).contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            }
          }
          if tab == 1 {
            Toggle(
              "学习工作习惯",
              isOn: Binding(
                get: { memory.profile.learning },
                set: { flag in memory.update { $0.learning = flag } })
            ).toggleStyle(.switch).controlSize(.small)
          }
        }.frame(width: 238)
        Divider()
        if let item = chosen {
          detail(item)
        } else {
          VStack(spacing: 12) {
            Spacer()
            Image(systemName: tab == 1 ? "sparkles" : "square.stack.3d.up").font(.system(size: 34))
              .foregroundStyle(Color.launcherAccent)
            Text(!query.isEmpty ? "没有匹配的技能" : tab == 1 ? "等待发现重复操作" : "先试一份技能模板").font(
              .title3.bold())
            Text(tab == 1 ? "开启学习后，相同流程成功两次会出现在这里。也可以从已完成任务直接保存。" : "从晨间简报开始，也可以导入同事分享的技能。")
              .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 290)
            Button("查看模板") {
              tab = 2
              query = ""
              selection = nil
            }
            Spacer()
          }.frame(maxWidth: .infinity)
        }
      }
    }
  }
  func detail(_ item: SkillPick) -> some View {
    let card = item.card
    let saved = library.items.first { $0.id == item.saved }
    let result = Result { try card.recipe.grants(model.engine.catalog) }
    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(card.name).font(.title2.bold()).lineLimit(2)
        Spacer()
        if let saved {
          Button {
            attempt { try library.pin(saved.id) }
          } label: {
            Image(systemName: saved.pinned ? "pin.fill" : "pin")
          }.help("置顶或取消置顶")
          Menu {
            Button("复制为新技能") {
              var copy = card
              copy.name = String(card.name.prefix(43)) + " 副本"
              page = .edit(copy, nil)
            }
            Button("删除技能…", role: .destructive) { deleting = saved }
          } label: {
            Image(systemName: "ellipsis.circle")
          }.fixedSize()
        } else if tab == 1 {
          Button("忽略") { memory.hide(item.hintID, until: .distantFuture) }.buttonStyle(.link)
        }
      }
      if !card.keywords.isEmpty { Text(card.keywords).font(.callout).foregroundStyle(.secondary) }
      ScrollView {
        VStack(alignment: .leading, spacing: 9) {
          if case .success(let grants) = result {
            ForEach(Array(grants.enumerated()), id: \.element.id) { i, g in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(String(format: "%02d", i + 1)).font(.caption.monospaced().bold())
                    .foregroundStyle(Color.launcherAccent)
                  Text(g.tool.name).fontWeight(.medium)
                  Spacer()
                  if g.tool.confirmation { Text("需确认").font(.caption).foregroundStyle(.orange) }
                }
                Text(g.tool.summary).font(.callout).foregroundStyle(.secondary).fixedSize(
                  horizontal: false, vertical: true)
                if let condition = g.condition {
                  Text("仅当 " + condition).font(.caption.monospaced()).foregroundStyle(Color.launcherAccent)
                }
              }.padding(11).launcherCard(radius: 11)
            }
          } else if case .failure(let error) = result {
            Text(library.describe(card.recipe))
            Text(error.localizedDescription).foregroundStyle(.orange)
            Text("到「智能执行 → 插件库」安装并启用匹配的插件，或编辑技能替换工具。").foregroundStyle(.secondary)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        Button(item.saved == nil ? "编辑并保存" : "编辑 / 组合") {
          message = ""
          page = .edit(card, item.saved)
        }
        Button("分享…", systemImage: "square.and.arrow.up") { page = .share(card) }
        Spacer()
        Button("准备运行", systemImage: "play.fill") { page = .run(card) }.buttonStyle(LauncherActionStyle()).disabled((try? result.get()) == nil)
      }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct SkillMatches: View {
  @ObservedObject var library: SkillLibrary
  let query: String
  var body: some View {
    let items = library.match(query)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(items.isEmpty ? "没有匹配的技能" : "找到 \(items.count) 项技能").font(.headline)
        Spacer()
        SkillDoor(library: library) { Label("技能中心", systemImage: "square.stack.3d.up") }
      }
      ForEach(items) { item in
        SkillDoor(library: library, page: .run(item.card)) {
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(item.card.name).fontWeight(.medium)
              Text(library.describe(item.card.recipe)).font(.callout).foregroundStyle(.secondary)
                .lineLimit(2)
            }
            Spacer()
            Text("准备运行").foregroundStyle(Color.launcherAccent)
          }.padding(12).background(Color.launcherAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }
  }
}
