import SwiftUI

/// Skills are scoped to the workspace. Workflows stay local to the device.
struct AutomationDesk: View {
    @ObservedObject var library: SkillLibrary
    @ObservedObject var memory: LeMemory
    @ObservedObject var tray: HandoffCenter
    @ObservedObject var hub: GoalCenter
    let compact: Bool
    enum Category: String, CaseIterable {
        case all = "全部", flows = "工作流", skills = "技能", templates = "模板", learned = "学到的", history = "执行历史"
    }
    @Binding var category: Category
    @State private var query = ""
    @State private var editing: HandoffFlow?

    var body: some View {
        let matches: (String) -> Bool = { query.leTrim.isEmpty || $0.localizedStandardContains(query.leTrim) }
        let flows = tray.flows.filter { matches($0.name + " " + $0.summary) }
        let skills = picks.filter { matches($0.card.name + " " + $0.card.keywords + " " + library.describe($0.card.recipe)) }
        let history = hub.jobs.filter { $0.state.terminal && $0.engine?.skill != nil && matches($0.title) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                ListFilter("查找技能或工作流", text: $query, voice: false).frame(maxWidth: 255)
                Spacer(minLength: 0)
                Button("接力盘") { tray.model.manage(.handoff) }
                Button("新建工作流") { editing = HandoffFlow() }
                SkillDoor(library: library) { Text("技能中心") }
            }.controlSize(compact ? .small : .regular)
            Picker("自动化分类", selection: $category) {
                ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    if category == .history {
                        if let last = tray.last, matches(last.name) {
                            LibraryLine(icon: "arrow.triangle.branch", name: last.name, detail: "最近一次工作流 · " + last.summary) {
                                Button("另存") { editing = last.duplicate() }
                            }
                        }
                        ForEach(history) { job in
                            LibraryLine(icon: "clock", name: job.title, detail: job.state.rawValue + " · " + job.updated.formatted()) {
                                Button("查看记录") { hub.openTask(job.id) }
                            }
                        }
                        Text("这里显示当前空间已结束的技能任务和本次接力盘最近一次操作。").font(.callout).foregroundStyle(.secondary)
                    } else {
                        if category == .learned {
                            SkillDoor(library: library, tab: 1) { Text("查看学习设置与建议") }
                        }
                        ForEach(skills) { pick in
                            LibraryLine(icon: "square.stack.3d.up", name: pick.card.name,
                                        detail: pick.reason + " · " + library.describe(pick.card.recipe)) {
                                SkillDoor(library: library, page: .edit(pick.card, pick.saved)) {
                                    Text(pick.saved == nil ? "另存" : "编辑")
                                }
                                SkillDoor(library: library, page: .run(pick.card)) { Text("准备运行") }
                            }
                        }
                        if category == .all || category == .flows {
                            ForEach(flows) { flow in
                                let builtin = HandoffFlow.samples.contains { $0.id == flow.id }
                                LibraryLine(icon: "arrow.triangle.branch", name: flow.name,
                                            detail: (builtin ? "内置工作流" : "我的工作流") + " · " + flow.summary) {
                                    Button(builtin ? "复制" : "编辑") {
                                        editing = builtin ? flow.duplicate() : flow
                                    }
                                    Button("选取材料") {
                                        tray.model.manage(.handoff, objectID: flow.id)
                                    }
                                }
                            }
                        }
                        if skills.isEmpty && (flows.isEmpty || !(category == .all || category == .flows)) {
                            Text(query.isEmpty ? "暂无此类自动化，可从模板开始。" : "没有匹配的技能或工作流")
                                .foregroundStyle(.secondary).padding()
                        }
                    }
                }
            }.id(category)
        }.sheet(item: $editing) { flow in HandoffEditor(center: tray, flow: flow) }
    }

    private var picks: [SkillPick] {
        switch category {
        case .all, .skills:
            library.items.map { .init(card: $0.card, reason: $0.pinned ? "置顶技能" : "小乐技能", saved: $0.id) }
        case .templates: SkillCard.templates.map { .init(card: $0, reason: "自动化模板") }
        case .learned: library.picks().filter { $0.saved == nil }
        default: []
        }
    }

}

struct ProjectSpace: View {
    @ObservedObject var base: ProjectKnowledge
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("在项目中查找资料、提问", text: $query).textFieldStyle(.roundedBorder)
                KnowledgeDoor(base: base, query: query) { Text("项目知识库") }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if base.projects.isEmpty {
                        ContentUnavailableView {
                            Label("尚未关联项目", systemImage: "books.vertical")
                        } description: {
                            Text("在项目知识库中添加工程、资料和规范，即可使用 AI 工作空间。")
                        } actions: {
                            KnowledgeDoor(base: base) { Text("管理项目") }
                        }
                    }
                    ForEach(base.projects) { project in
                        let active = project.id == base.current?.id
                        LibraryLine(icon: active ? "folder.fill" : "folder", name: project.name,
                                    detail: (active ? "当前项目 · " : "") + "\(project.documents.count) 份文档 · \(project.tasks.count) 个待办 · \(project.skills.count) 项技能") {
                            KnowledgeDoor(base: base, target: project.id, query: query) {
                                Text(query.isEmpty ? "资料与来源" : "查找资料")
                            }
                            KnowledgeDoor(base: base, target: project.id, query: query, atlas: true) {
                                Text("AI 工作空间")
                            }
                        }
                    }
                }
            }
            Text("在 AI 工作空间中查看代码地图、项目时间线、历史经验并规划任务。").font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct ToolConnections: View {
    @ObservedObject var hub: GoalCenter
    @ObservedObject var plugins: PluginLibrary
    let compact: Bool
    enum Category: String, CaseIterable {
        case builtin = "内置工具", links = "应用连接", plugins = "插件库", permissions = "任务授权"
    }
    @Binding var category: Category
    @State private var managePlugins = false
    @State private var revoke: GoalJob?
    private var engine: EngineHost { hub.model.engine }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                LinkMenuButton(hub: hub)
                Button("插件管理") { managePlugins = true }
                Spacer()
                EngineButton(hub: hub, center: hub.model.assistant)
            }.controlSize(compact ? .small : .regular)
            Picker("工具分类", selection: $category) {
                ForEach(Category.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    switch category {
                    case .builtin:
                        ForEach(EngineTool.core) { tool in
                            LibraryLine(icon: "wrench.and.screwdriver", name: tool.name, detail: tool.summary) {
                                Text(tool.confirmation ? "调用前确认" : "任务内可用").foregroundStyle(.secondary)
                            }
                        }
                    case .links:
                        ForEach(LinkFamily.allCases, id: \.self) { family in
                            LibraryLine(icon: family.icon, name: family.rawValue,
                                        detail: family.tools.map(\.rawValue).joined(separator: " · ")) {
                                LinkMenuButton(hub: hub, family: family)
                            }
                        }
                    case .plugins:
                        if plugins.tools.isEmpty { Text("尚未安装插件。打开插件管理可导入或查看模板。").foregroundStyle(.secondary) }
                        ForEach(plugins.tools) { entry in
                            LibraryLine(icon: entry.plugin.kind.icon, name: entry.plugin.name, detail: entry.plugin.summary) {
                                Text(entry.enabled ? "已启用" : "未启用")
                            }
                        }
                    case .permissions:
                        Text("授权仅对单次智能执行有效。点击查看可核对工具范围或按原流程重新授权。").foregroundStyle(.secondary)
                        ForEach(hub.active.filter { $0.engine != nil }) { job in
                            let allowed = engine.authorized(job.id)
                            LibraryLine(icon: "checkmark.shield", name: job.title,
                                        detail: (allowed ? "已授权" : "未授权") + " · " + (job.engine?.grants.map(\.tool.name).joined(separator: "、") ?? "")) {
                                Button("查看") { hub.openTask(job.id) }
                                if allowed { Button("撤销…") { revoke = job } }
                            }
                        }
                    }
                }
            }.id(category)
        }.sheet(isPresented: $managePlugins) {
            EngineStudio(host: engine, library: plugins, objective: hub.model.assistant.prompt, plugins: true)
        }.confirmationDialog("撤销「\(revoke?.title ?? "")」的授权并停止后续执行？",
                              isPresented: Binding(get: { revoke != nil }, set: { if !$0 { revoke = nil } }),
                              titleVisibility: .visible, presenting: revoke) { job in
            Button("撤销授权", role: .destructive) { engine.revoke(job.id) }
        }
    }
}

private struct LibraryLine<Actions: View>: View {
    let icon: String
    let name: String
    let detail: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color.launcherAccent).frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).lineLimit(3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            actions().fixedSize().controlSize(.small)
        }.padding(13).launcherCard(radius: 12)
    }
}
