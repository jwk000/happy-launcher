import SwiftUI
import Carbon.HIToolbox

extension SearchCenter {
    func handleKey(_ event: NSEvent) -> Bool {
        guard active, !cardsOnly else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .command {
            if let digit = Int(event.charactersIgnoringModifiers ?? ""), (1...SearchScope.allCases.count).contains(digit) {
                selectScope(SearchScope.allCases[digit - 1])
                return true
            }
            switch Int(event.keyCode) {
            case kVK_ANSI_K: showActions()
            case kVK_ANSI_R: rescan()
            case kVK_Return:
                if let current, actions(for: current).contains(.reveal) { perform(.reveal, on: current) }
            default: return false
            }
            return true
        }
        guard flags.isEmpty else { return false }
        switch Int(event.keyCode) {
        case kVK_UpArrow: move(-1)
        case kVK_DownArrow: move(1)
        case kVK_Return, kVK_ANSI_KeypadEnter: submit()
        case kVK_Escape where actionsVisible: actionsVisible = false
        default: return false
        }
        return true
    }
}

struct CompactSearchView: View {
    @ObservedObject var center: SearchCenter
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.launcherAccent).font(.title2)
                VoiceTextField("搜索应用、文件、窗口、便签和命令…", text: $center.text)
                    .textFieldStyle(.plain).font(.system(size: 20, weight: .medium)).focused($focused)
                    .accessibilityLabel("万能搜索")
                if !center.text.isEmpty {
                    Button { center.text = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }.help("清空")
                }
                Button("esc") { center.model.closeSearch?(true) }.font(.caption.monospaced())
                    .padding(.horizontal, 7).padding(.vertical, 4).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).padding(.horizontal, 24).frame(height: 70)
            SearchResults(center: center)
        }
        .launcherPanel(radius: 21)
        .onAppear { focused = true }
        .onChange(of: center.focus) { _, _ in focused = true }
    }
}

struct SearchResults: View {
    @ObservedObject var center: SearchCenter
    private let accent = Color.launcherAccent

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                ForEach(Array(SearchScope.allCases.enumerated()), id: \.element) { i, scope in
                    let selected = center.currentScope == scope
                    Button { center.selectScope(scope) } label: {
                        Label(scope.rawValue, systemImage: scope.symbol).font(.callout.weight(.medium)).lineLimit(1)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(selected ? accent.opacity(0.16) : .clear, in: Capsule())
                            .foregroundStyle(selected ? accent : .secondary)
                            .contentShape(Capsule())
                    }.help("\(scope.rawValue) · ⌘\(i + 1)")
                }
                Spacer(minLength: 4)
                if center.busy || center.indexing { ProgressView().controlSize(.small) }
                Button { center.rescan() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 26, height: 26)
                }.help("重新扫描 · ⌘R")
                Button {
                    center.model.closeSearch?(false)
                    center.model.manage(.search)
                } label: { Image(systemName: "slider.horizontal.3").frame(width: 26, height: 26) }.help("管理搜索目录与快捷键")
            }.buttonStyle(.plain).padding(.horizontal, 15).padding(.bottom, 12)
            Divider()
            if center.needsPermission {
                HStack {
                    Text("当前可切回应用。要按标题切换具体窗口，请允许辅助功能后刷新。")
                    Spacer()
                    Button("去授权") {
                        center.model.closeSearch?(false)
                        center.model.projects.requestPermission()
                    }
                }.font(.callout).padding(12).background(.orange.opacity(0.10))
            }
            if center.actionsVisible, let current = center.current {
                actionMenu(current)
            } else if center.hits.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text(center.busy || center.indexing ? "正在搜索…" : "没有匹配结果").font(.title3.bold())
                    Text(center.currentScope == .files ? "可在搜索设置中添加自定义目录，或输入本地绝对路径。" :
                            "试试应用名、拼音首字母、文件名或窗口标题。")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { list }
            Divider()
            HStack(spacing: 14) {
                if !center.message.isEmpty {
                    Text(center.message).foregroundStyle(accent).lineLimit(1).help(center.message)
                } else {
                    Text(center.actionsVisible ? "Esc 返回结果" : "↑ ↓ 选择").foregroundStyle(.secondary)
                    Text("↩ " + (center.actionsVisible ? "确认" : center.current?.primary ?? "打开"))
                }
                Spacer(minLength: 6)
                if !center.hits.isEmpty {
                    Text("\(center.position + 1) / \(center.hits.count)").monospacedDigit().foregroundStyle(.secondary)
                    Button(center.actionsVisible ? "返回" : "更多操作  ⌘K") { center.showActions() }.buttonStyle(.plain)
                        .foregroundStyle(accent)
                }
            }.font(.callout).padding(.horizontal, 23).frame(height: 44)
        }
    }

    private var list: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(center.hits) { hit in
                        SearchRow(hit: hit, selected: hit.id == center.current?.id, recent: center.recents.contains(hit.id),
                                  accent: accent, open: { center.perform(.open, on: hit) },
                                  options: { center.showActions(for: hit) })
                        .contextMenu {
                            ForEach(center.actions(for: hit)) { action in
                                Button(action == .open ? hit.primary : action.rawValue, systemImage: action.icon) {
                                    center.perform(action, on: hit)
                                }
                            }
                        }.id(hit.id)
                    }
                }.padding(10)
            }
            .onChange(of: center.current?.id, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private func actionMenu(_ item: SearchHit) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.headline).padding(.horizontal, 14).padding(.vertical, 8)
                ForEach(Array(center.actions(for: item).enumerated()), id: \.element) { index, action in
                    Button {
                        center.perform(action, on: item)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: action.icon).frame(width: 22)
                            Text(action == .open ? item.primary : action.rawValue)
                            Spacer()
                            if index == center.actionIndex { Image(systemName: "return") }
                        }.padding(12).background(index == center.actionIndex ? accent.opacity(0.14) : .clear,
                                                 in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(12)
        }
    }
}

private struct SearchRow: View {
    let hit: SearchHit
    let selected: Bool
    let recent: Bool
    let accent: Color
    let open: () -> Void
    let options: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 9) {
            Button(action: open) {
                HStack(spacing: 14) {
                    if case .app(let url, _) = hit.target {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 34, height: 34)
                    } else {
                        Image(systemName: hit.icon).font(.system(size: 16, weight: .medium))
                            .foregroundStyle(selected ? accent : .secondary).frame(width: 34, height: 34)
                            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(hit.title).lineLimit(1).truncationMode(.middle).font(.system(size: 14, weight: .medium))
                            if hit.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                            if hit.running { Circle().fill(.green).frame(width: 6, height: 6).accessibilityLabel("运行中") }
                        }
                        Text(hit.subtitle).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if recent { Image(systemName: "clock").font(.caption).foregroundStyle(.secondary) }
                    Text(selected ? hit.primary + "  ↩" : hit.scope.rawValue)
                        .font(.callout).foregroundStyle(selected ? accent : .secondary)
                }.contentShape(Rectangle())
            }.help(hit.subtitle)
            Button(action: options) { Image(systemName: "ellipsis").frame(width: 28, height: 30).contentShape(Rectangle()) }
                .help("更多操作").accessibilityLabel("更多操作")
        }.buttonStyle(.plain).padding(.leading, 12).padding(.trailing, 6).frame(height: 56)
            .background(selected ? accent.opacity(0.13) : .primary.opacity(hover ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 11))
            .onHover { hover = $0 }
    }
}

struct SearchManagement: View {
    @ObservedObject var center: SearchCenter
    @ObservedObject var hotKey: GlobalHotKey
    @ObservedObject var projects: ProjectController
    @Binding var appID: String
    @Binding var alias: String

    var body: some View {
        Form {
            Section("快速启动") {
                DictationShortcutControl(hotKey: hotKey, search: true)
                Text("输入名称、拼音或首字母，↑ ↓ 选择，回车打开，⌘K 显示操作。使用 app:、file:、win:、note:、cmd: 限定类型。命令需进入详情后运行。")
                HStack {
                    Text("已发现 \(center.apps.count) 个应用")
                    Spacer()
                    Button("重新扫描") { center.preload(force: true) }
                }
            }.id(SettingsAnchor.search)
            Section("应用别名") {
                Picker("应用", selection: $appID) {
                    Text("选择应用…").tag("")
                    ForEach(center.apps) { app in
                        Text(app.title + (center.aliases[app.id].map { " · " + $0 } ?? "")).tag(app.id)
                    }
                }.onChange(of: appID) { _, key in alias = center.aliases[key] ?? "" }
                HStack {
                    VoiceTextField("输入别名，例如将 Visual Studio Code 设为 vs。留空保存可移除。", text: $alias)
                        .onSubmit { if !appID.isEmpty { center.saveAlias(alias, id: appID) } }
                    Button("保存别名") { center.saveAlias(alias, id: appID) }
                        .disabled(appID.isEmpty || alias == (center.aliases[appID] ?? ""))
                }.disabled(appID.isEmpty)
            }.id(SettingsAnchor.aliases)
            Section("文件和文件夹") {
                Toggle("使用 Spotlight 搜索个人目录中的名称及近期文件", isOn: Binding(
                    get: { center.spotlightEnabled }, set: { center.setSpotlight($0) }))
                Text("可另外指定搜索目录。仅在本机内存中索引名称与路径，跳过隐藏项、软件包内部及常见缓存目录。每次最多 50,000 项。")
                    .foregroundStyle(.secondary)
                ForEach(center.roots, id: \.self) { root in
                    HStack {
                        Text(root).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("移除") { center.updateRoots(center.roots.filter { $0 != root }) }
                    }
                }
                HStack {
                    Button("添加搜索目录…", systemImage: "folder.badge.plus") { center.addFolder() }
                    Spacer()
                    if center.indexing { ProgressView().controlSize(.small) }
                    Text("自定义目录 · \(center.fileCount) 项").foregroundStyle(.secondary)
                }
                if !center.indexStatus.isEmpty { Text(center.indexStatus).foregroundStyle(.orange) }
            }.id(SettingsAnchor.files)
            Section("窗口和记录") {
                HStack {
                    Text(projects.permission ? "可按应用名、窗口标题和文档路径检索" : "尚未允许辅助功能，目前可切换到运行中的应用。")
                    Spacer()
                    if !projects.permission { Button("授权辅助功能…") { projects.requestPermission() } }
                }
                HStack {
                    Text("只在本机记录最近打开的 20 个对象标识或路径。不会保存查询词和窗口标题。")
                    Spacer()
                    Button("清空最近使用") { center.clearRecent() }.disabled(center.recents.isEmpty)
                }
            }.id(SettingsAnchor.recent)
        }.formStyle(.grouped)
        .onAppear { center.preload(); projects.permission = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            projects.permission = AXIsProcessTrusted()
        }
    }
}
