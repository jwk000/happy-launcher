import SwiftUI

struct KnowledgeDoor<Content: View>: View {
  let base: ProjectKnowledge
  var target: UUID?
  var query = ""
  var atlas = false
  @ViewBuilder var label: () -> Content
  @State private var open = false
  var body: some View {
    Button {
      open = true
    } label: {
      label()
    }.sheet(isPresented: $open) {
      KnowledgeDesk(
        base: base, workspace: base.space, target: target, query: query,
        mode: atlas && base.current != nil ? .atlas : .browse)
    }
  }
}
struct KnowledgeAnswer: View {
  @ObservedObject var base: ProjectKnowledge
  let query: String
  @State private var matches = [KnowledgeHit]()
  @State private var origin: UUID?
  @State private var revision = UUID()
  var body: some View {
    let (project, words) = base.context(query)
    VStack(alignment: .leading, spacing: 10) {
      if let p = project {
        Label(p.name + " · 项目知识", systemImage: "books.vertical.fill").font(.headline)
          .foregroundStyle(Color.launcherAccent)
        if origin == p.id {
          if words.isEmpty {
            Text(base.overview(p)).font(.callout).textSelection(.enabled)
          }
          ForEach(matches.prefix(3)) { hit in
            VStack(alignment: .leading, spacing: 4) {
              Text(hit.kind.rawValue + " · " + hit.title).fontWeight(.medium).lineLimit(1)
              Text(verbatim: hit.excerpt.isEmpty ? hit.detail : hit.excerpt).foregroundStyle(
                .secondary
              ).lineLimit(hit.id == matches.first?.id ? 4 : 2).textSelection(.enabled)
            }
          }
          if matches.isEmpty { Text("没有匹配的本机资料。试试更短的关键词，或刷新项目来源。").foregroundStyle(.secondary) }
          if let suggestion = base.suggestions(p, query: words, hit: matches.first).first {
            Label(suggestion.card.name + " · " + suggestion.reason, systemImage: "sparkles").font(
              .callout
            ).lineLimit(2)
          }
        }
        HStack {
          KnowledgeDoor(base: base, target: p.id, query: words, atlas: true) {
            Label("AI 工作空间", systemImage: "sparkles")
          }.buttonStyle(LauncherActionStyle())
          KnowledgeDoor(base: base, target: p.id, query: words) { Text("查看来源与运行技能") }
        }
      } else {
        Text(base.projects.isEmpty ? "先创建一个项目并关联资料。" : "没有找到指定项目，请核对项目名称。")
        KnowledgeDoor(base: base) { Label("项目知识库", systemImage: "books.vertical") }
      }
    }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(
      Color.launcherAccent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12)
    )
    .onReceive(base.model.goals.$book.dropFirst()) { _ in revision = UUID() }
    .onReceive(base.model.store.$data.dropFirst()) { _ in revision = UUID() }
    .onReceive(base.model.planner.$book.dropFirst()) { _ in revision = UUID() }
    .onReceive(base.objectWillChange) { _ in revision = UUID() }
    .task(id: (project?.id.uuidString ?? "") + query + revision.uuidString) {
      origin = nil
      if let project {
        let found = await base.search(project, words)
        if !Task.isCancelled {
          matches = found
          origin = project.id
        }
      }
    }
  }
}
enum KnowledgePageMode {
  case atlas
  case browse
  case edit(KnowledgeProject, Bool)
  case launch(KnowledgeProject, SkillCard, KnowledgeHit?)
}
struct KnowledgeDesk: View {
  @ObservedObject var base: ProjectKnowledge
  let workspace: String
  @State var target: UUID?
  @State var query = ""
  @State var mode = KnowledgePageMode.browse
  @State private var kind: KnowledgeKind?
  @State private var message = ""
  @State private var removing = false
  @State private var indexing = false
  @State private var refresh = UUID()
  @Environment(\.dismiss) private var dismiss
  private var model: LauncherModel { base.model }
  private var project: KnowledgeProject? {
    if let target { return base.projects.first { $0.id == target } }
    return base.current
  }
  private func reset() {
    target = nil
    mode = .browse
    kind = nil
    query = ""
    message = ""
    refresh = UUID()
  }
  private func activate(_ id: UUID) {
    do {
      try base.select(id)
      reset()
    } catch { message = error.localizedDescription }
  }
  private func update(_ p: KnowledgeProject, _ source: KnowledgeRefresh) {
    message = ""
    Task {
      do {
        try await base.refresh(p.id, source: source)
        guard project?.id == p.id else { return }
        refresh = UUID()
        switch source {
        case .folder: message = "工程文档索引已更新"
        case .repo: message = "已刷新分支、改动和近期提交"
        case .document: message = "已读取飞书正文并保存在本机"
        }
      } catch {
        if project?.id == p.id {
          message = error is CancellationError ? "已停止读取" : error.localizedDescription
        }
      }
    }
  }
  private func newProject() {
    mode = .edit(.init(workspace: workspace, name: ""), true)
    message = ""
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack(spacing: 11) {
        CompanionFace(headphones: false).frame(width: 36, height: 36)
        if case .atlas = mode {
          Text("小乐 AI 工作空间").font(.title2.bold())
        } else {
          Text("项目知识库").font(.title2.bold())
        }
        if case .browse = mode {
          Menu(project?.name ?? "选择项目") {
            ForEach(base.projects) { p in Button(p.name) { activate(p.id) } }
          }.frame(maxWidth: 166).disabled(base.projects.isEmpty)
          Spacer()
          if let p = project {
            Button("AI 工作空间", systemImage: "sparkles") {
              mode = .atlas
              message = ""
            }.buttonStyle(LauncherActionStyle()).fixedSize()
            Button("管理关联", systemImage: "link") {
              mode = .edit(p, false)
              message = ""
            }.disabled(base.busy != nil)
            Menu {
              Button("移除项目…", role: .destructive) { removing = true }
            } label: {
              Image(systemName: "ellipsis.circle")
            }.fixedSize()
          }
          Button("新建项目", systemImage: "plus") { newProject() }
        } else {
          Spacer()
          Button("返回知识库", systemImage: "chevron.left") {
            mode = .browse
            message = ""
          }
        }
        Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if workspace != base.space {
        Text("请在新工作空间中重新打开。")
        Spacer()
      } else {
        switch mode {
        case .browse:
          if let p = project {
            banner(p)
            KnowledgeBrowser(
              base: base, project: p, query: $query, kind: $kind, refresh: refresh,
              run: { card, hit in
                mode = .launch(p, card, hit)
                message = ""
              }, update: { update(p, $0) }, close: { dismiss() }
            )
            .id(p.id)
          } else {
            Spacer()
            VStack(spacing: 14) {
              Image(systemName: "books.vertical.fill").font(.system(size: 44)).foregroundStyle(
                Color.launcherAccent)
              Text("为正在做的项目建立知识库").font(.title2.bold())
              Text("关联工程、文档与任务，在同一处查找依据，复用上次成功的步骤。").foregroundStyle(.secondary)
              Button("创建第一个项目") { newProject() }.buttonStyle(LauncherActionStyle()).controlSize(
                .large)
            }.frame(maxWidth: .infinity)
            Spacer()
          }
        case .atlas:
          if let p = project {
            AtlasDesk(
              base: base, project: p, prompt: query,
              launch: { card, hit in
                mode = .launch(p, card, hit)
                message = ""
              }, refresh: { update(p, .folder) }
            ).id(p.id)
          } else {
            Text("请先关联项目。")
            Spacer()
          }
        case .edit(let draft, let creating):
          KnowledgeEditor(base: base, draft: draft, creating: creating) { id in
            reset()
            target = id
            if !creating { activate(id) }
          }
        case .launch(let p, let card, let source):
          SkillLaunch(library: model.skills, card: card, project: p, source: source) { dismiss() }
        }
      }
      if !base.error.isEmpty || !message.isEmpty || base.busy != nil {
        HStack {
          if base.busy != nil {
            ProgressView().controlSize(.small)
            Text("正在读取来源…")
            Button("停止") { base.stop() }
          }
          Text(base.error.isEmpty ? message : base.error).font(.callout).lineLimit(2).textSelection(
            .enabled)
        }
      }
    }.padding(20).frame(width: 822, height: 632).launcherPresentation()
      .onReceive(model.store.$data) { value in
        if (value.workspaces.first { $0.id == value.activeWorkspaceID }?.id
          ?? value.workspaces.first?.id) != workspace
        {
          dismiss()
        }
      }
      .confirmationDialog("移除这个项目及其本机缓存？原文件、飞书文档、便签、任务和技能会保留。", isPresented: $removing) {
        Button("移除项目", role: .destructive) {
          do {
            if let p = project {
              try base.remove(p.id)
              reset()
            }
          } catch { message = error.localizedDescription }
        }
      }
      .confirmationDialog(
        "索引工程文档和已开启的代码类型？正文摘录与符号会保存在本机，可能包含内部资料。", isPresented: $indexing
      ) {
        Button("索引本机文档") { if let p = project { update(p, .folder) } }
      }
  }
  private func banner(_ p: KnowledgeProject) -> some View {
    let suggested = base.suggestedContext()
    let tasks = base.tasks(p).filter { !$0.done && !$0.event }.count
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label(p.name, systemImage: "folder.fill").font(.title3.bold()).lineLimit(1)
        Spacer()
        if let other = suggested, other.id != p.id {
          Button("切换到已选工程 · " + other.name) { activate(other.id) }.lineLimit(1)
        } else {
          Text("\(tasks) 项待办   ·   \(base.jobs(p).count) 条任务   ·   \(p.skills.count) 个已关联技能").font(
            .callout)
        }
      }
      HStack {
        if let folder = p.folder {
          Button("索引工程", systemImage: "doc.text.magnifyingglass") { indexing = true }.help(
            folder.path)
          Text(
            p.scan.map {
              "\($0.pages.count) 份" + ($0.limited ? " · 部分索引" : "") + " · "
                + $0.date.formatted(date: .abbreviated, time: .shortened)
            } ?? "尚未读取"
          ).font(.caption)
        }
        Spacer()
        if let repo = p.repo {
          Text(
            p.git.map {
              $0.branch + " · \($0.changes) 项改动 · "
                + $0.date.formatted(date: .abbreviated, time: .shortened)
            } ?? "尚无仓库快照"
          ).font(.caption).lineLimit(1)
          Button("刷新 Git", systemImage: "arrow.clockwise") { update(p, .repo) }.help(repo.path)
        }
        if p.repo == nil && p.folder == nil { Text("可在「管理关联」中添加工程目录与 Git 仓库。").font(.callout) }
      }.disabled(base.busy != nil)
    }.padding(15).launcherPanel(radius: 15)
  }
}

struct KnowledgeBrowser: View {
  @ObservedObject var base: ProjectKnowledge
  let project: KnowledgeProject
  @Binding var query: String
  @Binding var kind: KnowledgeKind?
  let refresh: UUID
  let run: (SkillCard, KnowledgeHit?) -> Void
  let update: (KnowledgeRefresh) -> Void
  let close: () -> Void
  @State private var hits = [KnowledgeHit]()
  @State private var selected: String?
  @State private var online: UUID?
  @State private var error = ""
  @State private var revision = UUID()
  private var model: LauncherModel { base.model }
  private var content: some View {
    let chosen = hits.first { $0.id == selected } ?? hits.first
    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        VoiceTextField("搜索项目资料，如「上次怎么处理发布问题」", text: $query).textFieldStyle(.roundedBorder).controlSize(
          .large)
        Picker("", selection: $kind) {
          Text("全部来源").tag(nil as KnowledgeKind?)
          ForEach(KnowledgeKind.allCases, id: \.self) { k in Text(k.rawValue).tag(Optional(k)) }
        }.labelsHidden().frame(width: 112)
        Button("成功经验", systemImage: "clock.arrow.circlepath") {
          kind = .job
          query = "成功经验"
        }
        Button {
          revision = UUID()
        } label: {
          Image(systemName: "arrow.clockwise")
        }.help("重新查询本地记录")
      }
      HStack(alignment: .top, spacing: 14) {
        VStack(alignment: .leading, spacing: 8) {
          Text("本机检索 · \(hits.count) 条").font(.callout).foregroundStyle(.secondary)
          ScrollView {
            LazyVStack(spacing: 6) {
              ForEach(hits) { hit in
                Button {
                  selected = hit.id
                  error = ""
                } label: {
                  VStack(alignment: .leading, spacing: 5) {
                    Label(hit.kind.rawValue, systemImage: hit.kind.icon).font(.caption)
                      .foregroundStyle(Color.launcherAccent)
                    Text(verbatim: hit.title).fontWeight(.semibold).lineLimit(1)
                    Text(verbatim: hit.excerpt.isEmpty ? hit.detail : hit.excerpt).font(.caption)
                      .lineLimit(2).foregroundStyle(.secondary)
                  }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(11)
                    .background(
                      chosen?.id == hit.id
                        ? Color.launcherAccent.opacity(0.13) : Color.primary.opacity(0.035),
                      in: RoundedRectangle(cornerRadius: 10)
                    ).contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            }
          }
        }.frame(width: 276)
        Divider()
        VStack(alignment: .leading, spacing: 10) {
          if let item = chosen {
            detail(item).id(item.id)
          } else {
            Text("当前没有匹配的资料").font(.headline)
            Text("可换个关键词，或在「管理关联」加入说明、便签和任务。关联目录后请点击「索引工程」。").foregroundStyle(.secondary)
            Spacer()
          }
          if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.orange) }
          Divider()
          actions(chosen)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
  var body: some View {
    let key = [query, kind?.rawValue ?? "", revision.uuidString, refresh.uuidString].joined(
      separator: " | ")
    content.onChange(of: query) { _, _ in
      selected = nil
      error = ""
    }
    .onChange(of: kind) { _, _ in
      selected = nil
      error = ""
    }
    .task(id: key) {
      if !query.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
      guard !Task.isCancelled else { return }
      var result = await base.search(project, query, kind: kind)
      if query == "成功经验", kind == .job {
        let ids = Set(
          base.jobs(project).filter { SkillRecipe.learned($0) != nil }.map { $0.id.uuidString })
        result.removeAll { !ids.contains($0.key) }
      }
      guard !Task.isCancelled else { return }
      hits = result
    }
    .onReceive(model.goals.$book.dropFirst()) { _ in revision = UUID() }
    .onReceive(model.store.$data.dropFirst()) { _ in revision = UUID() }
    .onReceive(model.planner.$book.dropFirst()) { _ in revision = UUID() }
    .confirmationDialog(
      "通过本机飞书登录读取这份文档？最多缓存 128 KiB 正文。",
      isPresented: Binding(get: { online != nil }, set: { if !$0 { online = nil } }),
      presenting: online
    ) { id in
      Button("读取并缓存") { update(.document(id)) }
    }
  }
  private func detail(_ hit: KnowledgeHit) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(verbatim: hit.title).font(.title3.bold()).lineLimit(2).textSelection(.enabled)
      Text(verbatim: hit.detail + (hit.date.map { " · " + $0.formatted() } ?? "")).foregroundStyle(
        .secondary
      ).font(.caption).lineLimit(2).textSelection(.enabled)
      ScrollView {
        Text(verbatim: hit.text.isEmpty ? hit.title : hit.text).textSelection(.enabled).frame(
          maxWidth: .infinity, alignment: .leading
        ).padding(10)
      }.launcherCard(radius: 10).frame(minHeight: 70)
      HStack {
        Button("复制片段") { model.copy(hit.excerpt.isEmpty ? hit.title : hit.excerpt) }
        Button("交给接力盘") {
          do {
            try model.handoff.insert([
              HandoffItem(
                .text(hit.text.isEmpty ? hit.title : hit.text),
                project.name + " · " + hit.kind.rawValue)
            ])
            error = "已加入接力盘"
          } catch { self.error = error.localizedDescription }
        }
        Spacer()
        switch hit.kind {
        case .file, .code:
          Button("定位原文") {
            do {
              if let u = try project.folder?.file(hit.key) {
                NSWorkspace.shared.activateFileViewerSelecting([u])
              }
            } catch { self.error = error.localizedDescription }
          }
        case .feishu:
          Button(hit.date == nil ? "读取飞书" : "刷新飞书") { online = UUID(uuidString: hit.key) }.disabled(
            base.busy != nil)
          Button("打开") {
            if let d = project.documents.first(where: { $0.id.uuidString == hit.key }),
              let url = URL(string: d.url), let safe = try? KnowledgeDocument("", address: d.url),
              safe.url == d.url
            {
              NSWorkspace.shared.open(url)
            }
          }
        case .note:
          Button("打开便签") {
            close()
            model.manage(.notes, objectID: hit.key)
          }
        case .task:
          Button("查看事项") {
            if let t = model.planner.item(hit.key) {
              close()
              model.planner.show(t)
            }
          }
        case .job:
          Button("执行记录") {
            close()
            model.goals.show(UUID(uuidString: hit.key))
          }
        default: EmptyView()
        }
      }.controlSize(.small)
    }
  }
  private func actions(_ hit: KnowledgeHit?) -> some View {
    let choices = base.suggestions(project, query: query, hit: hit)
    return VStack(alignment: .leading, spacing: 8) {
      Label("推荐技能", systemImage: "sparkles").font(.headline).foregroundStyle(Color.launcherAccent)
      if choices.isEmpty { Text("请关联已保存技能或成功的任务记录。").font(.callout).foregroundStyle(.secondary) }
      ForEach(choices.prefix(3)) { a in
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(a.card.name).fontWeight(.medium).lineLimit(1)
            Text(a.reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer()
          Button(a.history == nil ? "准备运行" : "复用步骤") { run(a.card, hit) }.controlSize(.small)
        }
      }
    }
  }
}
