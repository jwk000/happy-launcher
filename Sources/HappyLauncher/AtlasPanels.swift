import SwiftUI

struct AtlasTransferDesk: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  var select: (AtlasPlan) -> Void
  @State var origin: UUID?
  @State private var filter = ""
  @State private var pending: UUID?
  @State private var error = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("从其他项目借用成功步骤").font(.title3.bold())
      Text("仅在本页查看所选项目可复用的工具流程。不会跨项目检索正文、传递旧输入或自动授权。").foregroundStyle(.secondary)
      HStack {
        Menu("选择来源项目") {
          ForEach(base.projects.filter { $0.id != project.id }) { p in
            Button(p.name) { pending = p.id }
          }
        }.fixedSize()
        if let id = origin, let source = try? base.project(id) {
          Text(source.name)
          Image(systemName: "arrow.right")
          Text(project.name).fontWeight(.semibold)
          Spacer()
          Button("结束查看") {
            origin = nil
            error = ""
            filter = ""
          }
        }
      }
      if let origin {
        ListFilter("筛选技能和工具", text: $filter)
        let options = base.experiences(from: origin, to: project.id, filter: filter)
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            if options.isEmpty {
              Text("没有匹配的成功流程。完成一项智能执行任务并关联到来源项目后再试。").foregroundStyle(.secondary)
            }
            ForEach(options) { item in
              HStack {
                VStack(alignment: .leading, spacing: 5) {
                  Text(item.card.name).font(.headline)
                  Text(base.model.skills.describe(item.card.recipe)).font(.callout)
                  Text(item.rationale).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("迁移到当前项目") {
                  do { select(try base.transfer(item, to: project.id)) } catch {
                    self.error = error.localizedDescription
                  }
                }.buttonStyle(LauncherActionStyle())
              }.padding(14).background(
                Color.launcherAccent.opacity(0.085), in: RoundedRectangle(cornerRadius: 12))
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        if base.projects.count < 2 { Text("请在当前工作空间创建或关联第二个项目。").foregroundStyle(.secondary) }
        Spacer()
      }
      Text(error).foregroundStyle(.orange)
    }.padding(12)
      .confirmationDialog(
        "本次允许查看来源项目已成功的工具流程和完成时间？",
        isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
        presenting: pending
      ) { id in
        Button("仅本次查看") {
          origin = id
          filter = ""
          error = ""
        }
      }
  }
}

struct AtlasHistoryDesk: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  @State private var all = false
  @State private var query = ""
  @State private var range = 0
  @State private var note = ""
  @State private var message = ""
  @State private var remove: UUID?
  var body: some View {
    let start =
      range == 0
      ? nil
      : Calendar.current.date(
        byAdding: .day, value: 1 - range, to: Calendar.current.startOfDay(for: Date()))
    let events = base.events(
      all ? Set(base.projects.map(\.id)) : [project.id], filter: query, since: start)
    return VStack(alignment: .leading, spacing: 11) {
      HStack {
        ListFilter("过滤项目、提交、任务或决策", text: $query)
        Picker("", selection: $range) {
          Text("全部时间").tag(0)
          Text("今天").tag(1)
          Text("7 天").tag(7)
          Text("30 天").tag(30)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
        Toggle("本工作空间全部项目", isOn: $all).toggleStyle(.switch).controlSize(.small)
      }
      HStack {
        VoiceTextField("记录「" + project.name + "」的一条决策或进展", text: $note).textFieldStyle(.roundedBorder)
        Button("记录", systemImage: "flag.fill") {
          do {
            try base.record(note, in: project.id)
            note = ""
            message = ""
          } catch { message = error.localizedDescription }
        }.buttonStyle(LauncherActionStyle()).disabled(note.leTrim.isEmpty)
      }
      if !message.isEmpty { Text(message).foregroundStyle(.orange) }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 7) {
          if events.isEmpty {
            Text("没有匹配的时间记录。可以记录一条决策，或刷新 Git 与工程索引。").foregroundStyle(.secondary)
          }
          ForEach(Array(events.prefix(500).enumerated()), id: \.element.id) { i, e in
            if i == 0 || !Calendar.current.isDate(events[i - 1].date, inSameDayAs: e.date) {
              Text(e.date.formatted(date: .complete, time: .omitted)).font(.headline).padding(
                .top, 6)
            }
            HStack(alignment: .top, spacing: 12) {
              Text(e.date.formatted(date: .omitted, time: .shortened)).font(
                .callout.monospacedDigit()
              ).foregroundStyle(.secondary)
              Image(systemName: e.icon).frame(width: 20).foregroundStyle(Color.launcherAccent)
              VStack(alignment: .leading, spacing: 5) {
                Text(e.name + " · " + e.category).font(.caption.bold()).foregroundStyle(
                  Color.launcherAccent)
                Text(verbatim: e.text).textSelection(.enabled)
              }
              Spacer()
              if let id = e.milestone {
                Button("移除") { remove = id }.buttonStyle(.link).disabled(project.id != e.project)
              }
            }.padding(10).launcherCard(radius: 10)
          }
        }.padding(3).frame(maxWidth: .infinity, alignment: .leading)
      }
      Text("共 \(events.count) 项 · 最多显示最近 500 项，文件使用最后修改时间。").font(.caption).foregroundStyle(
        .secondary)
    }.confirmationDialog(
      "移除这条项目决策？", isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
      presenting: remove
    ) { id in
      Button("移除", role: .destructive) {
        do { try base.edit(project.id) { $0.milestones?.removeAll { $0.id == id } } } catch {
          message = error.localizedDescription
        }
      }
    }
  }
}

struct AtlasCodeDesk: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  var refresh: () -> Void
  @State var query = ""
  @State private var path: String?
  @State private var message = ""
  @State private var enable = false
  private var files: [AtlasFile] { project.scan?.files ?? [] }
  private func configure(_ code: Bool, _ auto: Bool) {
    do {
      try base.edit(project.id) { p in
        p.includeCode = code
        p.autoIndex = auto
        if !code { p.scan?.pages.removeAll { $0.code != nil } }
      }
      message = ""
    } catch { message = error.localizedDescription }
  }
  var body: some View {
    let list = files
    let matched = list.filter { file in
      query.isEmpty || file.path.leHas(query) || file.code.outline.leHas(query)
    }
    let selected = matched.first { $0.path == path } ?? matched.first
    return VStack(alignment: .leading, spacing: 11) {
      HStack {
        Toggle(
          "索引代码",
          isOn: Binding(
            get: { project.includeCode == true },
            set: { flag in
              if flag { enable = true } else { configure(false, project.autoIndex == true) }
            }))
        Toggle(
          "自动更新 · 90 秒",
          isOn: Binding(
            get: { project.autoIndex == true },
            set: { flag in configure(project.includeCode == true, flag) }))
        Spacer()
        Button("增量更新", systemImage: "arrow.clockwise") { refresh() }.buttonStyle(
          LauncherActionStyle())
      }.toggleStyle(.switch).controlSize(.small).disabled(project.folder == nil || base.busy != nil)
      Text(project.folder == nil ? "请在管理关联中选择工程目录。" : "仅本地读取。自动更新会索引关联目录中的文档和已启用的代码类型，不刷新飞书或 Git。")
        .font(.callout).foregroundStyle(.secondary)
      if let scan = project.scan {
        Text(
          (scan.delta?.summary ?? "请更新索引") + "   ·   \(list.count) 个源码文件"
            + (scan.limited ? " · 已达到部分扫描上限" : "")
        ).font(.callout).foregroundStyle(Color.launcherAccent)
      }
      ListFilter("查找文件、类型、函数或模块", text: $query)
      HStack(alignment: .top, spacing: 14) {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(matched) { file in
              Button {
                path = file.path
              } label: {
                VStack(alignment: .leading, spacing: 5) {
                  Text(URL(fileURLWithPath: file.path).lastPathComponent).fontWeight(.medium)
                  Text(file.code.language + " · \(file.code.symbols.count) 个定义").font(.caption)
                    .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(11).background(
                  selected?.id == file.id
                    ? Color.launcherAccent.opacity(0.13) : Color.primary.opacity(0.04),
                  in: RoundedRectangle(cornerRadius: 10)
                ).contentShape(Rectangle())
              }.buttonStyle(.plain)
            }
          }
        }.frame(width: 216)
        Divider()
        if let f = selected {
          details(f, all: list).id(f.path)
        } else {
          Text(
            project.includeCode == true
              ? "没有匹配的符号。点击增量更新扫描 Swift、C#、Lua 和 Rust。" : "开启代码索引后可查看定义、模块和可能的文件依赖。"
          ).foregroundStyle(.secondary).padding()
          Spacer()
        }
      }
      if !message.isEmpty { Text(message).foregroundStyle(.orange) }
    }.confirmationDialog("允许在本机读取 Swift、C#、Lua 和 Rust 并保存符号、签名与调用线索？", isPresented: $enable) {
      Button("开启并更新") {
        configure(true, project.autoIndex == true)
        refresh()
      }
    }
  }
  func details(_ file: AtlasFile, all: [AtlasFile]) -> some View {
    let depends = file.linked(all)
    let callers = all.filter { !$0.linked([file]).isEmpty }
    return ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text(verbatim: file.path).font(.headline).textSelection(.enabled)
          Spacer()
          Button("定位源码") {
            do {
              if let url = try project.folder?.file(file.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
              }
            } catch { message = error.localizedDescription }
          }
        }
        if !file.code.imports.isEmpty {
          Text("模块 · " + file.code.imports.joined(separator: "、")).font(.callout)
        }
        links("可能调用", depends)
        links("可能被调用", callers)
        Text("按名称推断，未解析重载和动态派发。").font(.caption).foregroundStyle(.secondary)
        Divider()
        ForEach(Array(file.code.symbols.enumerated()), id: \.offset) { _, s in
          HStack(alignment: .top, spacing: 10) {
            Text("L\(s.line)").foregroundStyle(Color.launcherAccent).frame(
              width: 44, alignment: .leading)
            Text(verbatim: s.signature).textSelection(.enabled)
          }.font(.callout.monospaced())
        }
        if !file.code.calls.isEmpty {
          Text("调用线索 · " + file.code.calls.joined(separator: "、")).font(.callout).foregroundStyle(
            .secondary)
        }
      }.padding(5).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
  @ViewBuilder func links(_ title: String, _ values: [AtlasFile]) -> some View {
    if !values.isEmpty {
      Text(title).fontWeight(.semibold)
      ForEach(values.prefix(20)) { item in
        Button(item.path, systemImage: "arrow.turn.down.right") {
          query = ""
          path = item.id
        }.buttonStyle(.link)
      }
    }
  }
}
