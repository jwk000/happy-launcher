import SwiftUI

struct KnowledgeEditor: View {
  @ObservedObject var base: ProjectKnowledge
  @State var draft: KnowledgeProject
  let creating: Bool
  var done: (UUID) -> Void
  @State private var section = 0
  @State private var warning = ""
  @State private var filter = ""
  @State private var address = ""
  @State private var docName = ""
  private var model: LauncherModel { base.model }
  private func attempt(_ action: () throws -> Void) {
    do {
      warning = ""
      try action()
    } catch { warning = error.localizedDescription }
  }
  private func save() {
    attempt {
      guard draft.workspace == base.space else { throw WorkspaceError.message("工作空间已切换。") }
      if !address.leTrim.isEmpty { try addDocument() }
      draft.name = draft.name.leTrim
      if creating {
        try base.insert(draft)
      } else {
        try base.edit(draft.id) { p in
          var next = draft
          if next.folder == p.folder {
            next.scan = p.scan
            next.autoIndex = p.autoIndex
            next.includeCode = p.includeCode
          }
          next.milestones = p.milestones
          if next.repo == p.repo { next.git = p.git }
          next.documents = next.documents.map { doc in p.documents.first { $0.id == doc.id } ?? doc
          }
          p = next
        }
      }
      done(draft.id)
    }
  }
  private func choose(_ git: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    if panel.runModal() == .OK, let u = panel.url { attempt { try bind(u, git: git) } }
  }
  private func bind(_ u: URL, git: Bool, entry: String? = nil) throws {
    let folder = try KnowledgeRoot(u)
    let isRepo = FileManager.default.fileExists(atPath: u.appendingPathComponent(".git").path)
    if git {
      guard isRepo else { throw WorkspaceError.message("请选择含 .git 的仓库根目录。") }
      draft.repository(folder)
    } else {
      draft.directory(folder, entry: entry)
      if isRepo && draft.repo == nil { draft.repository(folder) }
    }
    if draft.name.leTrim.isEmpty { draft.name = u.lastPathComponent }
  }
  private func addDocument() throws {
    let doc = try KnowledgeDocument(docName, address: address)
    guard !draft.documents.contains(where: { $0.url == doc.url }) else {
      throw WorkspaceError.message("已关联这个链接。")
    }
    draft.documents.append(doc)
    address = ""
    docName = ""
  }
  private func folder(_ git: Bool) -> some View {
    let root = git ? draft.repo : draft.folder
    return VStack(alignment: .leading, spacing: 9) {
      HStack {
        Label(
          git ? "Git 仓库" : "工程目录",
          systemImage: git ? "point.3.connected.trianglepath.dotted" : "folder"
        ).font(.headline)
        Spacer()
        if git {
          if !model.git.repositories.isEmpty {
            Menu("已登记仓库") {
              ForEach(model.git.repositories) { repo in
                Button(repo.title) { attempt { try bind(repo.resource.resolvedURL(), git: true) } }
              }
            }.fixedSize()
          }
        } else {
          Menu("工程入口") {
            ForEach(model.projects.entries.filter { $0.resource != nil }) { entry in
              Button(entry.title) {
                attempt {
                  if let u = try entry.resource?.resolvedURL() {
                    try bind(u, git: false, entry: entry.id)
                  }
                }
              }
            }
          }.fixedSize().disabled(model.projects.entries.isEmpty)
        }
        Button("选择目录…") { choose(git) }
        if root != nil {
          Button("解除") { if git { draft.repository(nil) } else { draft.directory(nil) } }
        }
      }
      Text(verbatim: root?.path ?? "未关联").font(.callout.monospaced()).textSelection(.enabled)
        .foregroundStyle(.secondary)
    }.padding(13).background(
      Color.launcherAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
  }
  private var general: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("项目说明与工作约定").font(.headline)
      VoiceTextEditor(text: $draft.guide).font(.body).frame(height: 82).padding(6).launcherCard(
        radius: 10)
      folder(false)
      folder(true)
      Text("工程入口已有的待办会按入口标识加入项目。选择仓库根目录时也会预填 Git 关联。保存后可单独索引文档或刷新 Git，解除关联会清除对应缓存。").font(.callout)
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
  private var online: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("飞书文档与 Wiki").font(.headline)
      VoiceTextField("文档名称", text: $docName)
      HStack {
        VoiceTextField("https://团队.feishu.cn/docx/… 或 /wiki/…", text: $address)
        Button("添加链接") { attempt { try addDocument() } }.disabled(address.leTrim.isEmpty)
      }
      Text("保存只关联链接，移除网址的查询参数。返回知识库后点击「读取飞书」才会联网，并把最多 128 KiB 正文保存在本机。").font(.callout)
        .foregroundStyle(.secondary)
      ForEach(draft.documents) { d in
        HStack {
          VStack(alignment: .leading) {
            Text(d.name).fontWeight(.medium)
            Text(d.url).font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          Button("解除") { draft.documents.removeAll { $0.id == d.id } }
        }.padding(10).launcherCard(radius: 10)
      }
    }
  }
  private func row<T: Hashable>(_ id: T, _ label: String, _ extra: String, _ ids: Binding<Set<T>>)
    -> some View
  {
    Toggle(
      isOn: Binding(
        get: { ids.wrappedValue.contains(id) },
        set: { yes in
          if yes { ids.wrappedValue.insert(id) } else { ids.wrappedValue.remove(id) }
        })
    ) {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: label).fontWeight(.medium).lineLimit(1)
        if !extra.isEmpty {
          Text(verbatim: extra).font(.caption).lineLimit(2).foregroundStyle(.secondary)
        }
      }
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).launcherCard(radius: 10)
  }
  private func matches(_ name: String) -> Bool { filter.isEmpty || name.leHas(filter) }
  @ViewBuilder private var links: some View {
    switch section {
    case 2:
      ForEach(model.store.data.notes.filter { matches($0.title + " " + $0.text) }) { n in
        row(n.id, n.title, String(n.text.prefix(130)), $draft.notes)
      }
    case 3:
      ForEach(model.planner.ordered.filter { matches($0.title + " " + $0.memo) }) { t in
        if draft.entry != nil && draft.entry == t.project {
          Label(t.title + " · 工程入口自动关联", systemImage: "link").foregroundStyle(.secondary)
        } else {
          row(
            t.id, t.title, (t.done ? "已完成" : "未完成") + " · " + String(t.memo.prefix(100)),
            $draft.tasks)
        }
      }
    case 4:
      ForEach(model.goals.jobs.filter { matches($0.title) }) { job in
        if job.engine?.project?.id == draft.id {
          Label(job.title + " · 项目技能自动关联", systemImage: "link").foregroundStyle(.secondary)
        } else {
          row(
            job.id, job.title, job.state.rawValue + " · " + job.updated.formatted(), $draft.history)
        }
      }
    default:
      ForEach(model.skills.items.filter { matches($0.card.name + " " + $0.card.keywords) }) { s in
        row(s.id, s.card.name, model.skills.describe(s.card.recipe), $draft.skills)
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      VoiceTextField("项目名称", text: $draft.name).controlSize(.large)
      Picker("", selection: $section) {
        Text("项目与工程").tag(0)
        Text("飞书 \(draft.documents.count)").tag(1)
        Text("便签 \(draft.notes.count)").tag(2)
        Text("待办 \(draft.tasks.count)").tag(3)
        Text("持续任务 \(draft.history.count)").tag(4)
        Text("技能 \(draft.skills.count)").tag(5)
      }.labelsHidden().pickerStyle(.segmented).onChange(of: section) { _, _ in filter = "" }
      if section >= 2 { VoiceTextField("筛选已有内容，勾选后保存关联", text: $filter) }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 9) {
          if section == 0 {
            general
          } else if section == 1 {
            online
          } else {
            links
            Text(section == 5 ? "可以先去技能中心把模板保存到「我的」。" : "仅关联所选条目，原有内容保持不变。").foregroundStyle(
              .secondary
            ).font(.callout)
          }
        }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        Text(warning.isEmpty ? "知识库保存在本机，按工作空间分开。" : warning).foregroundStyle(
          warning.isEmpty ? Color.secondary : .orange)
        Spacer()
        Button(creating ? "创建项目" : "保存关联") { save() }.buttonStyle(LauncherActionStyle())
          .controlSize(
            .large)
      }
    }.textFieldStyle(.roundedBorder)
  }
}
