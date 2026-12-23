import SwiftUI

extension WorkspaceStore {
    var activeCards: [CardPlacement] {
        let id = activeWorkspace.id
        return data.cards.filter { $0.workspaceID == id }
    }

    @discardableResult
    func pinToActiveWorkspace(kind: String, sourceID: String, size: CardSize) -> String? {
        guard !isReadOnly else { return nil }
        return pin(kind: kind, sourceID: sourceID, workspaceID: activeWorkspace.id, size: size)
    }

    func resizeCard(_ id: String, to size: CardSize) {
        guard let index = data.cards.firstIndex(where: { $0.id == id }),
              data.cards[index].workspaceID == activeWorkspace.id, data.cards[index].size != size else { return }
        update { $0.cards[index].size = size }
    }

    /// Only permute the visible slots. Search results may be interleaved with
    /// hidden cards or cards belonging to a different workspace.
    func moveCard(_ id: String, to destination: Int, in visible: [CardPlacement]) {
        guard let source = visible.firstIndex(where: { $0.id == id }),
              visible.indices.contains(destination), source != destination else { return }
        let ids = Set(visible.map(\.id))
        let workspace = activeWorkspace.id
        let slots = data.cards.indices.filter { data.cards[$0].workspaceID == workspace && ids.contains(data.cards[$0].id) }
        guard slots.map({ data.cards[$0] }) == visible else { return }
        var reordered = visible
        reordered.insert(reordered.remove(at: source), at: destination)
        update { state in
            for (index, card) in zip(slots, reordered) { state.cards[index] = card }
        }
    }
}

struct StartCardOption: Identifiable {
    struct ID: Hashable {
        let kind: String
        let sourceID: String
    }
    let id: ID
    let title: String
    let pinned: Bool
}

struct StartCardGroup: Identifiable {
    let id: String
    let icon: String
    let options: [StartCardOption]

    @MainActor static func catalog(_ model: LauncherModel) -> [Self] {
        let store = model.store
        let pinned = Set(store.activeCards.map { StartCardOption.ID(kind: $0.kind, sourceID: $0.sourceID) })
        var groups = [Self]()
        func option(_ kind: String, _ source: String = "tool", _ title: String? = nil) -> StartCardOption {
            let id = StartCardOption.ID(kind: kind, sourceID: source)
            return .init(id: id, title: title ?? model.registry.cards[kind]?.title ?? kind, pinned: pinned.contains(id))
        }
        func add(_ name: String, _ icon: String, _ entries: [StartCardOption]) {
            if !entries.isEmpty { groups.append(Self(id: name, icon: icon, options: entries)) }
        }
        add("助手与日程", "calendar", [option("assistant"), option("activities", "active"), option("planner"),
                                      option("focus"), option("agenda"), option("journal")])
        add("单个待办", "checkmark.circle", model.planner.book.plans.filter { !$0.done }.map { option("todo", $0.id, $0.title) })
        add("工作现场", "rectangle.3.group", model.desk.scenes.map { option("scene", $0.id.uuidString, $0.name) })
        add("效率工具", "wand.and.stars", [option("handoff"), option("shots"), option("imageCompare"),
                                        option("batch"), option("textTools"), option("dictation", "voice")])
        add("快捷工作流", "arrow.triangle.branch", model.handoff.flows.map { option("handoffFlow", $0.id, $0.name) })
        add("命令与脚本", "terminal", model.commands.commands.map { option("command", $0.id, $0.name) })
        add("项目与窗口", "macwindow", model.projects.entries.map { option("project", $0.id, $0.title) })
        add("Git 仓库", "point.3.connected.trianglepath.dotted", model.git.repositories.map { option("git", $0.id, $0.title) })
        add("便签", "note.text", store.data.notes.map { option("note", $0.id, $0.title) })
        add("剪贴板", "clipboard", [option("clipboard-history", "history")] +
            store.data.clips.filter(\.retained).map { option("clip", $0.id, $0.title) })
        add("文件收藏", "folder", store.data.favorites.map { option("favorite", $0.id, $0.title) })
        add("比较预设", "arrow.left.arrow.right", store.comparisonPresets.map { option("comparison", $0.id, $0.title) })
        let devices = model.devices.devices
        var network = [option("transfers", "active")] + devices.map { option("device", $0.id, $0.name) }
        for profile in model.sync.profiles {
            let name = devices.first { $0.id == profile.id }?.name ?? profile.id
            network.append(option("sync", profile.id, "配置同步 · " + name))
        }
        add("设备与同步", "network", network)
        add("音乐播放器", "music.note", [option("music", "player")])
        return groups
    }
}

struct StartCardChoices: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var commands: LauncherViewModel
    var inManagement = false

    var body: some View {
        ForEach(StartCardGroup.catalog(model)) { group in
            Menu(group.id, systemImage: group.icon) {
                ForEach(group.options) { choice in
                    if let definition = model.registry.cards[choice.id.kind] {
                        Button {
                            model.search = ""
                            model.highlightedCard = store.pinToActiveWorkspace(
                                kind: choice.id.kind, sourceID: choice.id.sourceID, size: definition.defaultSize)
                        } label: {
                            Label(choice.title, systemImage: choice.pinned ? "checkmark" : definition.icon)
                        }.disabled(choice.pinned || store.isReadOnly)
                    }
                }
            }
        }
        if !inManagement {
            Divider()
            Button("整理工作空间…") { model.manage(.workspace) }
        }
    }
}
