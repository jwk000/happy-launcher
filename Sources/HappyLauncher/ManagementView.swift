import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("HappyLauncher", systemImage: "square.grid.2x2.fill")
                            .font(.system(size: 16, weight: .bold)).foregroundStyle(Color.launcherAccent)
                        Text("管理中心 · \(AppVersion.current)").font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 16).padding(.top, 20)
                    ManagementSidebar(model: model)
                    VStack(spacing: 10) {
                        ManagementShortcuts(model: model)
                        Button("返回开始屏幕", systemImage: "arrow.up.left.and.arrow.down.right") { model.presentStart?() }
                            .buttonStyle(.plain)
                    }.padding(.horizontal, 14).padding(.bottom, 16)
                }.frame(width: 198).background(Color.launcherPanel.opacity(0.38))
                Divider()
                if let feature = model.registry.features.first(where: { $0.id == model.section }) {
                    feature.makePage(model).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            StatusBarView(model: model, store: store)
        }
        .background(LauncherBackdrop().ignoresSafeArea())
        .scrollContentBackground(.hidden)
        .modifier(LauncherPresentations(model: model, commands: model.commands, isStart: false))
    }
}

struct StatusBarView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        HStack(spacing: 12) {
            if !store.errorMessage.isEmpty {
                Label(store.errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                Button("重试保存") { store.flush() }.disabled(store.isReadOnly)
            } else if !model.notice.isEmpty {
                Text(model.notice).textSelection(.enabled)
                Button { model.notice = "" } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain).help("关闭提示")
            } else {
                Text("本地工作台 · 菜单栏常驻").foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(store.saveStatus).foregroundStyle(.secondary)
        }.font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.launcherPanel.opacity(0.54))
            .overlay(alignment: .top) { Divider() }
    }
}

struct LauncherPresentations: ViewModifier {
    @ObservedObject var model: LauncherModel
    @ObservedObject var commands: LauncherViewModel
    let isStart: Bool
    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { model.startVisible == isStart ? commands.pendingCommand : nil },
                                 set: { if $0 == nil { commands.pendingCommand = nil } }),
                   onDismiss: { commands.runValues = [:] }) { command in
                RunCommandView(viewModel: commands, command: command).launcherPresentation()
            }
            .sheet(item: Binding(get: { model.startVisible == isStart ? model.pinRequest : nil },
                                 set: { model.pinRequest = $0 })) { request in
                PinCardView(model: model, store: model.store, request: request).launcherPresentation()
            }
    }
}

struct PinCardView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    let request: PinRequest
    @State private var workspaceID = ""
    @State private var size = CardSize.medium
    @Environment(\.dismiss) private var dismiss

    private var workspace: Workspace { store.data.workspaces.first { $0.id == workspaceID } ?? store.activeWorkspace }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("贴到开始屏幕").font(.title2.bold())
            Text("卡片与管理中心共享内容，移除卡片不会删除原对象。")
                .font(.callout).foregroundStyle(.secondary)
            let existing = store.data.cards.first {
                $0.workspaceID == workspace.id && $0.kind == request.kind && $0.sourceID == request.sourceID
            }
            Form {
                Picker("工作空间", selection: $workspaceID) {
                    ForEach(store.data.workspaces) { Text($0.name).tag($0.id) }
                }
                LabeledContent("尺寸") {
                    CardSizePicker(selection: existing?.size ?? size) { size = $0 }.disabled(existing != nil)
                }
            }
            if existing != nil {
                Text("此工作空间已有卡片，将保留原有尺寸与位置。").font(.callout).foregroundStyle(.secondary)
            }
            if request.kind == "clip" {
                Label("片段将保留，清空收纳历史不会删除它。", systemImage: "pin.fill").font(.callout)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("贴到屏幕") {
                    model.highlightedCard = store.pin(kind: request.kind, sourceID: request.sourceID,
                                                     workspaceID: workspace.id, size: size)
                    model.notice = "已贴到 \(workspace.name)"
                    dismiss()
                }.buttonStyle(LauncherActionStyle()).disabled(store.isReadOnly)
            }
        }.padding(28).frame(width: 440)
            .onAppear {
                workspaceID = store.activeWorkspace.id
                size = model.registry.cards[request.kind]?.defaultSize ?? .medium
            }
    }
}

struct WorkspaceManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var workspaceName = ""
    @State private var deletingWorkspace = false
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    LauncherHeading(title: "开始屏幕", icon: "square.grid.2x2")
                    Text("拖动卡片标题栏排序，点击卡片右上角的图标调整尺寸。").foregroundStyle(.secondary)
                }
                Spacer()
                DesktopButton(model: model)
                Button("预览开始屏幕", systemImage: "arrow.up.left.and.arrow.down.right") { model.presentStart?() }
            }
            HStack {
                WorkspacePicker(store: store).frame(width: 260)
                VoiceTextField("新工作空间名称", text: $workspaceName).textFieldStyle(.roundedBorder)
                Button("新建工作空间") {
                    let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    let workspace = Workspace(name: name)
                    store.update { $0.workspaces.append(workspace); $0.activeWorkspaceID = workspace.id }
                    workspaceName = ""
                }.disabled(workspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("删除工作空间…", role: .destructive) { deletingWorkspace = true }.disabled(store.data.workspaces.count <= 1)
            }
            HStack {
                Text("卡片").font(.headline)
                Spacer()
                Menu("添加卡片") {
                    StartCardChoices(model: model, store: store, commands: model.commands, inManagement: true)
                    Divider()
                    Menu("前往管理页选择…") {
                        Button("命令与脚本") { model.manage(.commands) }
                        Button("便签") { model.manage(.notes) }
                        Button("剪贴板") { model.manage(.clipboard) }
                        Button("文件收藏") { model.filesPage = .favorites; model.manage(.files) }
                        Button("项目与窗口") { model.manage(.projects) }
                        Button("Git 仓库") { model.manage(.git) }
                        Button("已配对设备") { model.devices.page = "已配对设备"; model.manage(.devices) }
                        Button("配置同步") { model.manage(.devices, objectID: "sync") }
                    }
                }
            }
            let cards = store.activeCards
            List {
                if cards.isEmpty { Text("到对应功能页选择“贴到屏幕”来添加卡片。").foregroundStyle(.secondary) }
                ForEach(cards) { card in
                    HStack(spacing: 14) {
                        Image(systemName: model.registry.cards[card.kind]?.icon ?? "questionmark.square")
                        Text(model.title(for: card)).lineLimit(1)
                        Spacer()
                        CardSizePicker(selection: card.size) { store.resizeCard(card.id, to: $0) }
                            .disabled(model.registry.cards[card.kind] == nil)
                        Button { move(card, in: cards, offset: -1) } label: { Image(systemName: "arrow.up") }
                            .disabled(cards.first?.id == card.id).help("上移卡片")
                        Button { move(card, in: cards, offset: 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(cards.last?.id == card.id).help("下移卡片")
                        Button("编辑原对象") { model.manage(card) }
                        Button { store.unpin(card.id) } label: { Image(systemName: "pin.slash") }.help("从屏幕移除，保留原对象")
                    }.padding(.vertical, 8)
                }
            }
            Text("布局自动保存。删除工作空间或移除卡片都不会删除命令、便签、片段或收藏。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).disabled(store.isReadOnly)
            .confirmationDialog("删除当前工作空间？", isPresented: $deletingWorkspace, titleVisibility: .visible) {
                Button("删除布局，保留内容", role: .destructive) {
                    let id = store.activeWorkspace.id
                    store.update {
                        $0.workspaces.removeAll { $0.id == id }
                        $0.cards.removeAll { $0.workspaceID == id }
                        $0.activeWorkspaceID = $0.workspaces.first?.id
                    }
                }
            }
    }
    private func move(_ card: CardPlacement, in cards: [CardPlacement], offset: Int) {
        guard let index = cards.firstIndex(where: { $0.id == card.id }), cards.indices.contains(index + offset) else { return }
        store.moveCard(card.id, to: index + offset, in: cards)
    }
}

struct WorkspacePicker: View {
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        Picker("工作空间", selection: Binding(get: { store.activeWorkspace.id }, set: { id in store.update { $0.activeWorkspaceID = id } })) {
            ForEach(store.data.workspaces) { Text($0.name).tag($0.id) }
        }.disabled(store.isReadOnly)
    }
}

enum SettingsAnchor: String, CaseIterable {
    case theme = "外观主题", launch = "启动与窗口", desktop = "桌面与卡片", shortcuts = "功能快捷键", privacy = "隐私与安全"
    case search = "快速启动", aliases = "应用别名", files = "文件和文件夹", recent = "窗口和记录"

    var page: ManagementSection {
        switch self {
        case .search, .aliases, .files, .recent: .search
        default: .settings
        }
    }
}

struct LauncherSettingsView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var hotKey: GlobalHotKey
    // Keep unsaved alias edits while switching tabs. Only Save writes to preferences.
    @State private var appID = ""
    @State private var alias = ""

    var body: some View {
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ToolNavigation(model: model, family: .settings)
                    Spacer()
                    Menu("定位设置", systemImage: "list.bullet") {
                        if model.section == .privacy {
                            ForEach(PrivacyTarget.allCases, id: \.self) { target in
                                Button(target.rawValue) { model.openPrivacy(target) }
                            }
                        } else {
                            ForEach(SettingsAnchor.allCases.filter { $0.page == model.section }, id: \.self) { target in
                                Button(target.rawValue) { scroll.scrollTo(target, anchor: .top) }
                            }
                        }
                    }.fixedSize()
                    if model.section == .search {
                        Button("打开搜索", systemImage: "magnifyingglass") { model.presentSearch?() }
                            .buttonStyle(LauncherActionStyle())
                    }
                }.padding(.horizontal, 24).padding(.top, 24)
                switch model.section {
                case .search:
                    SearchManagement(center: model.finder, hotKey: hotKey, projects: model.projects,
                                     appID: $appID, alias: $alias)
                case .privacy:
                    PrivacyCenter(model: model, store: model.store, devices: model.devices)
                default:
                    preferences
                }
            }
        }
    }

    private var preferences: some View {
        Form {
            Section("外观主题") {
                ThemeChooser()
                Text("选择后立即应用到所有窗口，下次启动时保留。").foregroundStyle(.secondary)
            }.id(SettingsAnchor.theme)
            Section("启动与窗口") {
                Text("关闭窗口后仍在菜单栏运行，使用菜单栏图标或全局快捷键打开开始屏幕。")
                Picker("全局唤起", selection: Binding(get: { hotKey.choice }, set: { hotKey.register($0) })) {
                    ForEach(HotKeyChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if !hotKey.errorMessage.isEmpty { Text(hotKey.errorMessage).foregroundStyle(.red) }
                Text("开始屏幕覆盖鼠标所在显示器的可用区域，保留菜单栏与 Dock。Esc 收起并返回之前的应用。")
            }.id(SettingsAnchor.launch)
            Section("桌面与卡片") {
                Button("开始屏幕与卡片") { model.manage(.workspace) }
                Button("任务中心") { model.manage(.activities) }
                DesktopButton(model: model)
            }.id(SettingsAnchor.desktop)
            Section("功能快捷键") {
                shortcut(.assistant, hotKey.assistantChoice.title)
                shortcut(.search, hotKey.searchChoice.title)
                shortcut(.shots, hotKey.shotChoice.title)
                shortcut(.handoff, hotKey.handoffChoice.title)
                shortcut(.dictation, hotKey.dictationChoice.title)
            }.id(SettingsAnchor.shortcuts)
            Section("隐私与安全") {
                Button("语音识别、自动复制与粘贴…") { model.openPrivacy(.speech) }
                Button("数据目录、导出与备份…") { model.openPrivacy(.storage) }
            }.id(SettingsAnchor.privacy)
        }.formStyle(.grouped)
    }

    @ViewBuilder private func shortcut(_ id: ManagementSection, _ value: String) -> some View {
        if let feature = model.registry.features.first(where: { $0.id == id }) {
            LabeledContent(feature.title) {
                Text(value).foregroundStyle(.secondary)
                Button("前往设置") { model.manage(id) }
            }
        }
    }
}
