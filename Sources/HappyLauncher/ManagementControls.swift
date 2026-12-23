import SwiftUI

/// Keep filtering separate from the editor's Find command and the global search window.
struct ListFilter: View {
    let title: String
    @Binding var text: String
    var voice: Bool
    var focusToken: UUID?
    @FocusState private var focused: Bool

    init(_ title: String, text: Binding<String>, voice: Bool = true, focusToken: UUID? = nil) {
        self.title = title
        _text = text
        self.voice = voice
        self.focusToken = focusToken
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            let field = TextField(title, text: $text).textFieldStyle(.plain)
                .accessibilityLabel(title).focused($focused)
            if voice { field.voiceInput() } else { field }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 22, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("清空筛选").accessibilityLabel("清空筛选")
            }
        }
        .padding(.leading, 9).padding(.trailing, 5).frame(height: 30)
        .background(Color.launcherPanel.opacity(0.8), in: shape)
        .overlay(shape.strokeBorder(focused ? Color.launcherAccent : Color.launcherLine).allowsHitTesting(false))
        .onChange(of: focusToken) { _, _ in focused = true }
    }
}

extension LauncherModel {
    func activeCard(kind: String, sourceID: String) -> CardPlacement? {
        let space = store.activeWorkspace.id
        return store.data.cards.first { $0.workspaceID == space && $0.kind == kind && $0.sourceID == sourceID }
    }

    func pinOrReveal(kind: String, sourceID: String) {
        guard let definition = registry.cards[kind], !sourceID.isEmpty else { return }
        if let existing = activeCard(kind: kind, sourceID: sourceID) {
            highlightedCard = existing.id
            presentStart?()
            return
        }
        guard !store.isReadOnly else { return }
        // Pinning history also changes its retention. Always explain that before saving it.
        if kind == "clip" {
            guard let clip = store.data.clips.first(where: { $0.id == sourceID }) else { return }
            if !clip.retained { requestPin(kind: kind, id: sourceID); return }
        }
        guard let id = store.pinToActiveWorkspace(kind: kind, sourceID: sourceID, size: definition.defaultSize) else { return }
        highlightedCard = id
        notice = "已贴到 \(store.activeWorkspace.name)"
    }
}

struct ScreenPin: View {
    let model: LauncherModel
    @ObservedObject private var store: WorkspaceStore
    let kind: String
    let id: String?
    let title: String
    let inMenu: Bool

    init(_ model: LauncherModel, _ kind: String, _ id: String?, title: String = "贴到屏幕", inMenu: Bool = false) {
        self.model = model
        store = model.store
        self.kind = kind
        self.id = id
        self.title = title
        self.inMenu = inMenu
    }

    var body: some View {
        let source = id ?? ""
        let pinned = model.activeCard(kind: kind, sourceID: source) != nil
        let action = pinned ? (kind == "clipboard-history" ? "查看历史面板卡片" : "查看卡片") : title
        let space = store.activeWorkspace.name
        let hint = pinned ? "在「\(space)」查看卡片" : "贴到开始屏幕「\(space)」"
        Group {
            if inMenu {
                Button(hint) { model.pinOrReveal(kind: kind, sourceID: source) }
                choose(source)
            } else {
                Menu {
                    choose(source)
                } label: {
                    Label(action, systemImage: pinned ? "pin.fill" : "pin")
                } primaryAction: {
                    model.pinOrReveal(kind: kind, sourceID: source)
                }
                .fixedSize().help(hint + " · 展开可自选工作空间和尺寸")
            }
        }.disabled(source.isEmpty || store.isReadOnly)
    }

    private func choose(_ source: String) -> some View {
        Button("选择工作空间与尺寸…") { model.requestPin(kind: kind, id: source) }
    }
}

/// These actions leave the current page (including local edits and filters) mounted.
struct ManagementShortcuts: View {
    let model: LauncherModel
    var body: some View {
        HStack(spacing: 10) {
            shortcut("新建悬浮便签", "square.and.pencil") { model.desktop.newNote() }
                .disabled(model.store.isReadOnly)
            NewPlanButton(planner: model.planner, compact: true)
            shortcut("打开万能搜索", "magnifyingglass") { model.presentSearch?() }
            ThemeSwitch()
        }
    }

    private func shortcut(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }
}

struct NewPlanButton: View {
    @ObservedObject var planner: DayPlanner
    var compact = false
    @State private var addingPlan = false

    var body: some View {
        Group {
            if compact {
                Button { addingPlan = true } label: {
                    Image(systemName: "calendar.badge.plus").font(.system(size: 15, weight: .medium))
                        .frame(width: 34, height: 32).contentShape(Rectangle())
                }.buttonStyle(.borderless).accessibilityLabel("新建待办或日程")
            } else {
                Button("新建待办", systemImage: "plus") { addingPlan = true }
                    .buttonStyle(LauncherActionStyle())
            }
        }
        .help("新建待办或日程").disabled(!planner.writable)
        .sheet(isPresented: $addingPlan) {
            PlanEditor(planner: planner, value: PlanItem(title: "")) {
                planner.model.notice = "已保存到日程与专注"
            }.launcherPresentation()
        }
    }
}
