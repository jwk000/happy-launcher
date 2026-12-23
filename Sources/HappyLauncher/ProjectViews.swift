import SwiftUI

struct ProjectsManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var projects: ProjectController
    @State private var query = ""
    @State private var deleting = false
    private var matches: [ProjectEntry] {
        projects.entries.filter { query.isEmpty || ($0.title + ($0.resource?.location ?? "")).localizedStandardContains(query) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !projects.permission {
                HStack {
                    Text("读取和绑定窗口需要辅助功能权限；直接打开 VS Code 工程不需要此权限。").font(.caption)
                    Button("授权辅助功能…") { projects.requestPermission() }
                }.foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                VStack {
                    ListFilter("搜索名称或工程路径", text: $query)
                    List(selection: $projects.selection) {
                        ForEach(matches) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                Label(entry.title, systemImage: entry.kind == "project" ? "folder.badge.gearshape" : "macwindow")
                                Text(projects.status(entry)).font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 6).tag(entry.id)
                        }
                    }
                }.frame(width: 280)
                Divider()
                if let entry = projects.selected {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            VoiceTextField("名称", text: Binding(get: { projects.selected?.title ?? "" }, set: { var copy = entry; copy.title = $0; projects.save(copy) }))
                                .font(.title2).disabled(store.isReadOnly)
                            Text(entry.appBundleID).font(.caption).foregroundStyle(.secondary)
                            Text(entry.resource?.location ?? (entry.kind == "application" ? "应用入口可跨重启使用；打开应用时由应用决定恢复的窗口。" : "仅当前 HappyLauncher 会话有效；可补充工程路径作为恢复入口。"))
                                .font(.callout.monospaced()).textSelection(.enabled)
                            Text(projects.status(entry)).foregroundStyle(.secondary)
                            HStack {
                                Button("切回 / 打开") { model.openProject(entry) }.buttonStyle(LauncherActionStyle()).disabled(projects.opening)
                                ScreenPin(model, "project", entry.id)
                                Button("重新绑定工程…") { projects.chooseProject(replacing: entry.id) }.disabled(store.isReadOnly)
                            }
                            if let resource = entry.resource {
                                HStack {
                                    Button("复制路径") { model.copy((try? resource.resolvedURL().path) ?? resource.location) }
                                    Button("Finder 定位") { if let url = try? resource.resolvedURL() { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                                    Button("加入 Git 仓库") { model.addProjectRepository(entry) }.disabled(store.isReadOnly)
                                }
                            }
                            Menu("绑定已有窗口（当前会话）") {
                                ForEach(projects.windows.filter { $0.appBundleID == entry.appBundleID }) { window in
                                    Button(window.title + (window.document.map { " · " + $0 } ?? "")) { projects.bind(window, to: entry) }
                                }
                                if projects.windows.isEmpty { Text("请授权并刷新窗口") }
                            }
                            Text("显式绑定优先切回所选窗口。未绑定的本机 VS Code 工程按完整路径定位；同名目录不会按标题混配。远程 SSH / 容器工程尚不支持。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("移除入口…", role: .destructive) { deleting = true }.disabled(store.isReadOnly)
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else { ContentUnavailableView("选择工程或窗口入口", systemImage: "macwindow", description: Text("支持本机目录、.code-workspace、应用与临时窗口。")) }
            }
            Text(projects.notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .onChange(of: projects.selection) { _, id in
            if let id, !matches.contains(where: { $0.id == id }) { query = "" }
        }
        .confirmationDialog("移除此入口？", isPresented: $deleting, titleVisibility: .visible) {
            Button("移除入口", role: .destructive) { if let entry = projects.selected { projects.remove(entry) } }
        } message: { Text("不会关闭窗口或删除工程文件，已有卡片将显示入口失效。") }
    }
}

struct ProjectCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var projects: ProjectController
    var body: some View {
        if let entry = projects.entries.first(where: { $0.id == card.sourceID }) {
            if entry.kind == "application" {
                Button { model.openProject(entry) } label: {
                    HStack(spacing: 12) {
                        if let url = (try? entry.resource?.resolvedURL()) ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.appBundleID) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 42, height: 42)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("切回 / 启动").font(.headline)
                            Text(projects.status(entry)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward").foregroundStyle(.secondary)
                    }.padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 11)).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(projects.opening)
                    .onChange(of: projects.notice) { _, text in model.notice = text }
                if card.size.showsDetails {
                    Text(entry.resource?.location ?? entry.appBundleID).font(.caption).textSelection(.enabled)
                    Spacer()
                    Button("管理应用入口") { model.manage(.projects, objectID: entry.id) }.controlSize(.small)
                }
            } else {
                Text(projects.status(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let path = entry.resource?.location { Text(path).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle) }
                Spacer(minLength: 0)
                HStack {
                    Button("切回 / 打开") { model.openProject(entry) }.disabled(projects.opening)
                    Menu {
                        Button("编辑与绑定…") { model.manage(.projects, objectID: entry.id) }
                        if let resource = entry.resource {
                            Button("复制路径") { model.copy((try? resource.resolvedURL().path) ?? resource.location) }
                            Button("Finder 定位") { if let url = try? resource.resolvedURL() { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
                            Button("查看 Git 仓库") { model.addProjectRepository(entry) }.disabled(store.isReadOnly)
                        }
                    } label: { Image(systemName: "ellipsis") }.frame(width: 26)
                }.controlSize(.small)
                    .onChange(of: projects.notice) { _, text in model.notice = text }
            }
        } else { MissingCardView() }
    }
}

@MainActor extension LauncherModel {
    func openProject(_ entry: ProjectEntry) {
        projects.open(entry) { [weak self] in if self?.startVisible == true { self?.dismissStart?() } }
    }
    func activateWindow(_ window: LiveWindow) {
        Task {
            do { try await projects.activate(window); if startVisible { dismissStart?() } }
            catch { projects.notice = error.localizedDescription }
        }
    }
    func addProjectRepository(_ entry: ProjectEntry) {
        guard let resource = entry.resource else { return }
        Task {
            do {
                let url = try resource.resolvedURL()
                guard try FileKind.read(url) == .folder else { throw WorkspaceError.message("多根工作区请在 Git 管理中选择实际仓库目录。") }
                try await git.add(url); manage(.git)
            } catch { projects.notice = error.localizedDescription }
        }
    }
}
