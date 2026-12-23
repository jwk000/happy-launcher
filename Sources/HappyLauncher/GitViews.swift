import SwiftUI

struct GitManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var git: GitController
    @State private var query = ""
    @State private var deleting = false
    @State private var clearing = false
    private var matches: [GitRepository] {
        git.repositories.filter { query.isEmpty || ($0.title + $0.resource.location).localizedStandardContains(query) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                LauncherHeading(title: "Git 仓库", icon: "point.3.connected.trianglepath.dotted")
                Picker("页面", selection: $git.page) { Text("状态与操作").tag("状态与操作"); Text("操作历史").tag("操作历史") }.labelsHidden().pickerStyle(.segmented).frame(width: 250)
                Spacer()
                Button("添加仓库 / worktree…", systemImage: "plus") { git.chooseRepository() }
                    .buttonStyle(LauncherActionStyle()).disabled(store.isReadOnly || git.busy)
                if git.busy { Button(git.cancelling ? "取消中…" : "取消任务") { git.cancel() }.disabled(git.cancelling) }
            }
            HStack(spacing: 20) {
                VStack {
                    ListFilter("搜索仓库或路径", text: $query)
                    List(selection: $git.selection) {
                        ForEach(matches) { repository in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(repository.title).fontWeight(.medium)
                                Text(git.errors[repository.id] ?? git.snapshots[repository.id]?.summary ?? "尚未刷新")
                                    .font(.caption).foregroundStyle(git.errors[repository.id] == nil ? Color.secondary : Color.orange).lineLimit(2)
                            }.padding(.vertical, 6).tag(repository.id)
                        }
                    }
                }.frame(width: 270)
                Divider()
                if let repository = git.selected {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            VoiceTextField("仓库名称", text: Binding(get: { git.selected?.title ?? "" }, set: { title in
                                store.update { data in
                                    if let i = data.repositories?.firstIndex(where: { $0.id == repository.id }) { data.repositories?[i].title = title }
                                }
                            })).font(.title2).disabled(store.isReadOnly)
                            Text(repository.resource.location).font(.caption.monospaced()).textSelection(.enabled)
                            HStack {
                                Button("刷新状态") { Task { await git.refresh(repository) } }.disabled(git.busy)
                                ScreenPin(model, "git", repository.id)
                                Button("打开工程") { model.openRepositoryProject(repository) }
                                Button("终端") { model.openRepositoryTerminal(repository) }
                            }
                            if let error = git.errors[repository.id] { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                            if git.page == "状态与操作" {
                                if let state = git.snapshots[repository.id] {
                                    Text(state.summary).font(.headline)
                                    Text("上游：\(state.upstream.isEmpty ? "未设置" : state.upstream) · 最近刷新：\(state.refreshedAt.formatted(date: .omitted, time: .standard))")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let operation = state.operation { Text("进行中：\(operation)").foregroundStyle(.orange) }
                                    HStack {
                                        Button("查看差异") { git.perform("查看差异", repository: repository) }
                                        Button("获取更新…") { git.perform("获取更新", repository: repository) }
                                        Button("仅快进更新…") { git.perform("仅快进更新", repository: repository) }
                                    }.disabled(git.busy || store.isReadOnly)
                                    HStack {
                                        Picker("本地分支", selection: $git.selectedBranch) {
                                            Text("请选择").tag("")
                                            ForEach(state.branches, id: \.self) { Text($0).tag($0) }
                                        }.frame(maxWidth: 340)
                                        Button("切换分支…") { git.perform("切换分支", repository: repository, branch: git.selectedBranch) }
                                            .disabled(git.selectedBranch.isEmpty || git.busy || store.isReadOnly)
                                    }
                                    Menu("保存常用命令") {
                                        Button("git status") { model.saveGitCommand(repository, script: "git status", title: "查看状态") }
                                        Button("git fetch --all") { model.saveGitCommand(repository, script: "git fetch --all", title: "获取更新") }
                                        Button("git diff") { model.saveGitCommand(repository, script: "git --no-pager diff", title: "查看差异") }
                                    }.disabled(store.isReadOnly)
                                    Text("保存的命令会进入「命令与脚本」，可编辑和贴屏幕；自定义脚本按其内容执行。内置写操作串行执行，运行前显示仓库与分支，重新检查状态。")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Divider()
                                Text(git.activeID == repository.id ? "当前任务实时日志" : "最近任务日志").font(.headline)
                                Text(git.output.isEmpty ? "执行操作后显示输出" : git.output).font(.caption.monospaced()).textSelection(.enabled)
                                HStack {
                                    Button("重新定位…") { git.chooseRepository(replacing: repository.id) }.disabled(git.busy || store.isReadOnly)
                                    Button("移除仓库入口…", role: .destructive) { deleting = true }.disabled(git.busy || store.isReadOnly)
                                }
                            } else {
                                ForEach(git.history.filter { $0.repositoryID == repository.id }) { entry in
                                    DisclosureGroup("\(entry.action) · \(entry.result) · \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))") {
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("\(entry.path)\n分支：\(entry.branch)").font(.caption)
                                            Text(entry.output.isEmpty ? "无输出" : entry.output).font(.caption.monospaced()).textSelection(.enabled)
                                            Button("复制日志") { model.copy(entry.output) }
                                        }
                                    }
                                }
                                Button("清空此仓库历史…", role: .destructive) { clearing = true }.disabled(git.busy || store.isReadOnly)
                            }
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else { ContentUnavailableView("添加或选择 Git 仓库", systemImage: "point.3.connected.trianglepath.dotted", description: Text("每个入口绑定实际 worktree，状态不按目录名猜测。")) }
            }
            Text(git.notice).foregroundStyle(.secondary).font(.callout)
        }.padding(24)
        .onChange(of: git.selection) { _, id in
            if let id, !matches.contains(where: { $0.id == id }) { query = "" }
        }
        .task(id: git.selection) {
            git.selectedBranch = ""
            if let repository = git.selected { await git.refresh(repository) }
        }
        .confirmationDialog("移除仓库入口？", isPresented: $deleting, titleVisibility: .visible) {
            Button("移除", role: .destructive) { if let repository = git.selected { git.remove(repository) } }
        } message: { Text("不会删除仓库、分支或文件。关联卡片会显示入口失效。") }
        .confirmationDialog("清空所选仓库历史？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { store.update { $0.gitHistory?.removeAll { $0.repositoryID == git.selection } } }
        }
    }
}

struct GitCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var git: GitController
    var body: some View {
        if let repository = git.repositories.first(where: { $0.id == card.sourceID }) {
            Text(git.errors[repository.id] ?? git.snapshots[repository.id]?.summary ?? "尚未刷新状态").font(.caption).lineLimit(2)
            if let date = git.snapshots[repository.id]?.refreshedAt { Text(date.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(.secondary) }
            if git.busy && git.activeID == repository.id {
                Text(git.notice).font(.caption)
                if card.size.showsDetails { Text(String(git.output.suffix(240))).font(.caption.monospaced()).lineLimit(4) }
                Button(git.cancelling ? "取消中…" : "取消任务") { git.cancel() }.disabled(git.cancelling)
            }
            Spacer(minLength: 0)
            HStack {
                Button("更新…") { git.perform("仅快进更新", repository: repository) }.disabled(git.busy || store.isReadOnly)
                Button("刷新") { Task { await git.refresh(repository) } }.disabled(git.busy)
                Button("获取更新…") { git.perform("获取更新", repository: repository) }.disabled(git.busy || store.isReadOnly)
                Menu {
                    Button("打开工程") { model.openRepositoryProject(repository) }
                    Button("查看差异") { git.perform("查看差异", repository: repository) }.disabled(git.busy)
                    Button("分支与历史…") { model.manage(.git, objectID: repository.id) }
                    Button("终端") { model.openRepositoryTerminal(repository) }
                } label: { Image(systemName: "ellipsis") }.frame(width: 24)
            }.controlSize(.small)
                .task(id: repository.id) { await git.refresh(repository) }
                .onChange(of: git.notice) { _, text in model.notice = text }
        } else { MissingCardView() }
    }
}

@MainActor extension LauncherModel {
    func openRepositoryProject(_ repository: GitRepository) {
        openProject(ProjectEntry(title: repository.title, resource: repository.resource))
    }
    func openRepositoryTerminal(_ repository: GitRepository) {
        do {
            let url = try repository.resource.resolvedURL()
            guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { throw WorkspaceError.message("未找到终端应用。") }
            NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { Task { @MainActor in self.git.notice = error.localizedDescription } }
            }
        } catch { git.notice = error.localizedDescription }
    }
    func saveGitCommand(_ repository: GitRepository, script: String, title: String) {
        do {
            let path = try repository.resource.resolvedURL().path
            commands.appendCommand(LauncherCommand(id: UUID().uuidString, name: repository.title + " · " + title, script: script, workingDirectory: path))
            manage(.commands, objectID: commands.selectedCommand?.id)
        } catch { git.notice = error.localizedDescription }
    }
}
