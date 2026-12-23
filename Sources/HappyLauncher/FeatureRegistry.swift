import AppKit
import SwiftUI

enum ManagementSection: String, CaseIterable, Identifiable {
    case assistant, planner, desk, handoff, shots, imageCompare, batch, diskScan, textTools, translation, search, commands, notes, clipboard, dictation, music, activities, files, projects, git, devices, workspace, privacy, settings, journal
    var id: String { rawValue }
}

@MainActor
struct FeatureDefinition: Identifiable {
    let id: ManagementSection
    let title: String
    let icon: String
    let makePage: (LauncherModel) -> AnyView
}

@MainActor
struct CardDefinition {
    let kind: String
    let title: String
    let icon: String
    let section: ManagementSection
    let defaultSize: CardSize
    let makeBody: (CardPlacement, LauncherModel) -> AnyView
}

@MainActor
struct FeatureRegistry {
    private(set) var features: [FeatureDefinition]
    private(set) var sidebar: SidebarLayout
    let cards: [String: CardDefinition]
    private let defaults: UserDefaults
    private static let orderKey = "managementFeatureOrder"

    mutating func moveFeatures(from source: IndexSet, to destination: Int) {
        features.move(fromOffsets: source, toOffset: destination)
        defaults.set(features.map { $0.id.rawValue }, forKey: Self.orderKey)
    }

    mutating func updateSidebar(_ change: (inout SidebarLayout) -> Void) {
        change(&sidebar)
        sidebar.save(to: defaults)
    }

    // Reorder only the visible slots, leaving hidden and out-of-group items in place.
    mutating func moveRows(in group: SidebarGroup, from source: IndexSet, to destination: Int) {
        guard let rows = sidebar.navigation(features).first(where: { $0.id == group })?.rows,
              !source.isEmpty, source.allSatisfy(rows.indices.contains),
              (0...rows.count).contains(destination) else { return }
        var moved = rows
        moved.move(fromOffsets: source, toOffset: destination)
        guard moved.map(\.id) != rows.map(\.id) else { return }
        // Keep all visible siblings together when dragging past another member of the same family.
        // Otherwise that member becomes the first representative and the row appears to jump back.
        let order = moved.map(\.id)
        let layout = sidebar
        let sourceIDs = group == .pinned ? layout.pinned : features.map(\.id)
        let reordered = order.flatMap { id in
            // Settings has a stable anchor. Its other tabs keep their original slots in split mode.
            if id.family == .settings && group != .pinned { return [id] }
            let members = layout.members(id, searching: false)
            return sourceIDs.filter { members.contains($0) && !layout.hidden.contains($0) }
        }
        let ids = Set(reordered)
        let slots = sourceIDs.indices.filter { ids.contains(sourceIDs[$0]) }
        guard slots.count == reordered.count else { return }
        if group == .pinned {
            updateSidebar { layout in
                for (index, id) in zip(slots, reordered) { layout.pinned[index] = id }
            }
        } else {
            let byID = Dictionary(uniqueKeysWithValues: features.map { ($0.id, $0) })
            for (index, id) in zip(slots, reordered) {
                if let feature = byID[id] { features[index] = feature }
            }
            defaults.set(features.map { $0.id.rawValue }, forKey: Self.orderKey)
            sidebar.save(to: defaults)
        }
    }

    static func builtins(defaults: UserDefaults = VaultPreferences.current) -> FeatureRegistry {
        let definitions: [CardDefinition] = [
            CardDefinition(kind:"assistant",title:"小乐助手",icon:"sparkles",section:.assistant,defaultSize:.medium) {
                AnyView(LeCard(center:$1.assistant,size:$0.size))
            },
            CardDefinition(kind:"planner",title:"今日待办",icon:"checklist",section:.planner,defaultSize:.medium) {
                AnyView(DayCard(planner:$1.planner,card:$0))
            },
            CardDefinition(kind:"focus",title:"专注计时",icon:"timer",section:.planner,defaultSize:.medium) {
                AnyView(DayCard(planner:$1.planner,card:$0))
            },
            CardDefinition(kind:"agenda",title:"日历",icon:"calendar",section:.planner,defaultSize:.medium) {
                AnyView(DayCard(planner:$1.planner,card:$0))
            },
            CardDefinition(kind:"journal",title:"语音记录",icon:"waveform",section:.planner,defaultSize:.medium) {
                AnyView(VoiceControls(journal:$1.planner.voice))
            },
            CardDefinition(kind:"scene",title:"工作现场",icon:"rectangle.3.group",section:.desk,defaultSize:.medium) {
                AnyView(SceneCard(desk:$1.desk,card:$0))
            },
            CardDefinition(kind:"todo",title:"待办",icon:"checkmark.circle",section:.planner,defaultSize:.medium) {
                AnyView(DayCard(planner:$1.planner,card:$0))
            },
            CardDefinition(kind:"handoff", title:"接力盘", icon:"tray.full", section:.handoff, defaultSize:.medium) {
                AnyView(HandoffCard(center:$1.handoff,card:$0))
            },
            CardDefinition(kind:"handoffFlow", title:"快捷工作流", icon:"arrow.triangle.branch", section:.handoff, defaultSize:.medium) {
                AnyView(HandoffCard(center:$1.handoff,card:$0))
            },
            CardDefinition(kind: "shots", title: "截图与贴图", icon: "viewfinder", section: .shots, defaultSize: .medium) {
                AnyView(UtilityCard(model: $1, section: .shots))
            },
            CardDefinition(kind: "imageCompare", title: "图片比较", icon: "rectangle.split.2x1", section: .imageCompare, defaultSize: .medium) {
                AnyView(UtilityCard(model: $1, section: .imageCompare))
            },
            CardDefinition(kind: "batch", title: "批量文件", icon: "square.stack.3d.up", section: .batch, defaultSize: .medium) {
                AnyView(UtilityCard(model: $1, section: .batch))
            },
            CardDefinition(kind: "textTools", title: "文本工具", icon: "text.alignleft", section: .textTools, defaultSize: .medium) {
                AnyView(UtilityCard(model: $1, section: .textTools))
            },
            CardDefinition(kind: "music", title: "音乐播放器", icon: "music.note", section: .music, defaultSize: .medium) {
                AnyView(MusicCard(model: $1, size: $0.size))
            },
            CardDefinition(kind: "dictation", title: "语音转文字", icon: "mic", section: .dictation, defaultSize: .medium) {
                AnyView(VoiceCard(model: $1, session: $1.dictation, size: $0.size))
            },
            CardDefinition(kind: "activities", title: "任务中心", icon: "list.bullet.rectangle", section: .activities, defaultSize: .medium) {
                AnyView(ActivityCard(size: $0.size, activities: $1.activities, model: $1))
            },
            CardDefinition(kind: "sync", title: "配置同步", icon: "arrow.triangle.2.circlepath", section: .devices, defaultSize: .medium) {
                AnyView(SyncStatusCard(card: $0, model: $1, sync: $1.sync, store: $1.store))
            },
            CardDefinition(kind: "device", title: "配对设备", icon: "desktopcomputer", section: .devices, defaultSize: .medium) {
                AnyView(DeviceCardContent(card: $0, model: $1, store: $1.store, devices: $1.devices))
            },
            CardDefinition(kind: "transfers", title: "传输状态", icon: "arrow.up.arrow.down", section: .devices, defaultSize: .large) {
                AnyView(TransferStatusCard(size: $0.size, model: $1, devices: $1.devices))
            },
            CardDefinition(kind: "project", title: "项目与窗口", icon: "macwindow", section: .projects, defaultSize: .medium) {
                AnyView(ProjectCardContent(card: $0, model: $1, store: $1.store, projects: $1.projects))
            },
            CardDefinition(kind: "git", title: "Git 仓库", icon: "point.3.connected.trianglepath.dotted", section: .git, defaultSize: .medium) {
                AnyView(GitCardContent(card: $0, model: $1, store: $1.store, git: $1.git))
            },
            CardDefinition(kind: "command", title: "命令", icon: "terminal", section: .commands, defaultSize: .medium) {
                AnyView(CommandCardContent(card: $0, model: $1, commands: $1.commands))
            },
            CardDefinition(kind: "note", title: "便签", icon: "note.text", section: .notes, defaultSize: .large) {
                AnyView(NoteCardContent(card: $0, model: $1, store: $1.store))
            },
            CardDefinition(kind: "clip", title: "剪贴片段", icon: "clipboard", section: .clipboard, defaultSize: .medium) {
                AnyView(ClipCardContent(card: $0, model: $1, store: $1.store))
            },
            CardDefinition(kind: "clipboard-history", title: "剪贴板历史", icon: "clock", section: .clipboard, defaultSize: .large) {
                AnyView(ClipboardHistoryCard(size: $0.size, model: $1, store: $1.store))
            },
            CardDefinition(kind: "comparison", title: "比较预设", icon: "arrow.left.arrow.right", section: .files, defaultSize: .medium) {
                AnyView(ComparisonCardContent(card: $0, model: $1, store: $1.store))
            },
            CardDefinition(kind: "favorite", title: "收藏", icon: "folder", section: .files, defaultSize: .medium) {
                AnyView(FavoriteCardContent(card: $0, model: $1, store: $1.store))
            }
        ]
        let settingsPage: (LauncherModel) -> AnyView = { model in
            AnyView(LauncherSettingsView(model: model, hotKey: model.hotKey))
        }
        let features = [
            FeatureDefinition(id:.assistant,title:"小乐助手",icon:"sparkles") {
                AnyView(LeWorkspace(center:$0.assistant,keys:$0.hotKey))
            },
            FeatureDefinition(id:.planner,title:"日程与专注",icon:"calendar") {
                AnyView(DayView(planner:$0.planner))
            },
            FeatureDefinition(id:.desk,title:"现场与布局",icon:"rectangle.3.group") {
                AnyView(DeskView(desk:$0.desk,projects:$0.projects))
            },
            FeatureDefinition(id:.handoff,title:"接力盘与工作流",icon:"tray.full") {
                AnyView(HandoffWorkspace(center:$0.handoff))
            },
            FeatureDefinition(id: .shots, title: "截图与贴图", icon: "viewfinder") {
                AnyView(ShotWorkspace(studio: $0.studio, hotKey: $0.hotKey))
            },
            FeatureDefinition(id: .imageCompare, title: "图片比较", icon: "rectangle.split.2x1") {
                AnyView(ImageComparisonView(studio: $0.studio))
            },
            FeatureDefinition(id: .batch, title: "批量文件", icon: "square.stack.3d.up") {
                AnyView(BatchView(model: $0, batch: $0.batch))
            },
            FeatureDefinition(id: .textTools, title: "文本工具", icon: "text.alignleft") {
                AnyView(TextToolsView(model: $0, tools: $0.textTools))
            },
            FeatureDefinition(id: .translation, title: "快速翻译", icon: "character.bubble") {
                AnyView(TranslationView(model: $0, surface: .page))
            },
            FeatureDefinition(id: .search, title: "万能搜索", icon: "magnifyingglass", makePage: settingsPage),
            FeatureDefinition(id: .activities, title: "任务中心", icon: "circle.grid.2x2") {
                AnyView(TaskDashboard(model: $0, activities: $0.activities))
            },
            FeatureDefinition(id: .music, title: "音乐播放器", icon: "music.note") { model in
                AnyView(MusicPlayerView(windows: model.music, player: model.music.player, embedded: true))
            },
            FeatureDefinition(id: .devices, title: "设备与同步", icon: "network") { AnyView(DevicesManagementView(model: $0, store: $0.store, devices: $0.devices)) },
            FeatureDefinition(id: .projects, title: "项目与窗口", icon: "macwindow") { AnyView(DeskView(desk: $0.desk, projects: $0.projects, showProjects: true)) },
            FeatureDefinition(id: .git, title: "Git 仓库", icon: "point.3.connected.trianglepath.dotted") { AnyView(GitManagementView(model: $0, store: $0.store, git: $0.git)) },
            FeatureDefinition(id: .commands, title: "命令与脚本", icon: "terminal") { model in
                AnyView(LauncherView(viewModel: model.commands, hotKey: model.hotKey,
                                     openSettings: { model.manage(.settings) },
                                     model: model))
            },
            FeatureDefinition(id: .notes, title: "便签", icon: "note.text") { AnyView(NotesManagementView(model: $0, store: $0.store)) },
            FeatureDefinition(id: .clipboard, title: "剪贴板", icon: "clipboard") { AnyView(ClipboardManagementView(model: $0, store: $0.store)) },
            FeatureDefinition(id: .dictation, title: "语音转文字", icon: "mic") {
                AnyView(DictationManagementView(model: $0))
            },
            FeatureDefinition(id: .journal, title: "语音记录", icon: "waveform") {
                AnyView(JournalWorkspace(model: $0, planner: $0.planner))
            },
            FeatureDefinition(id: .files, title: "文件", icon: "folder") { AnyView(FilesManagementView(model: $0, store: $0.store)) },
            FeatureDefinition(id: .diskScan, title: "硬盘扫描", icon: "internaldrive") {
                AnyView(DiskScanView(model: $0, scan: $0.diskScan))
            },
            FeatureDefinition(id: .workspace, title: "开始屏幕", icon: "square.grid.2x2") { AnyView(WorkspaceManagementView(model: $0, store: $0.store)) },
            FeatureDefinition(id: .privacy, title: "隐私与安全", icon: "hand.raised", makePage: settingsPage),
            FeatureDefinition(id: .settings, title: "设置", icon: "gearshape", makePage: settingsPage)
        ]
        // Preserve the user's order and append newly registered features in their default order.
        let saved = defaults.stringArray(forKey: orderKey) ?? []
        var remaining = Dictionary(uniqueKeysWithValues: features.map { ($0.id.rawValue, $0) })
        let ordered = saved.compactMap { remaining.removeValue(forKey: $0) }
            + features.filter { remaining[$0.id.rawValue] != nil }
        return FeatureRegistry(features: ordered, sidebar: SidebarLayout(defaults: defaults),
                               cards: Dictionary(uniqueKeysWithValues: definitions.map { ($0.kind, $0) }),
                               defaults: defaults)
    }
}

struct PinRequest: Identifiable {
    var id = UUID()
    var kind: String
    var sourceID: String
}

@MainActor
final class LauncherModel: ObservableObject {
    let dataDirectory: URL
    lazy var engine = EngineHost(self)
    lazy var goals = GoalCenter(self)
    lazy var memory = LeMemory(self)
    lazy var skills = SkillLibrary(self)
    lazy var knowledge = ProjectKnowledge(self)
    lazy var assistant = XiaoLe(self)
    lazy var planner = DayPlanner(self)
    lazy var desk = WorkDesk(self)
    lazy var handoff = HandoffCenter(self,directory:dataDirectory)
    lazy var studio = ImageStudio(self)
    let textTools = TextTools()
    lazy var translation = QuickTranslation()
    let batch = BatchController()
    var prepareScreenshot: (() -> (() -> Void))?
    lazy var finder = SearchCenter(model: self)
    var presentSearch: (() -> Void)?
    var closeSearch: ((Bool) -> Void)?
    lazy var desktop = FloatingWindows(model: self)
    lazy var music = MusicWindows(desktop: desktop)
    lazy var activities = ActivityCenter(model: self)
    var leaveStartForDesktop: (() -> Void)?
    let commands: LauncherViewModel
    let hotKey = GlobalHotKey()
    let dictation = Dictation()
    let store: WorkspaceStore
    let clipboardMonitor: ClipboardHistoryMonitor
    @Published private(set) var registry = FeatureRegistry.builtins()
    let projects: ProjectController
    let git: GitController
    let devices: DeviceController
    let sync: SyncController
    @Published var section: ManagementSection = .commands {
        didSet {
            if oldValue == .privacy && section != .privacy { privacyTarget = nil }
            if section != oldValue && (section == .dictation || oldValue == .dictation) {
                onDictationPageVisibility?()
            }
        }
    }
    @Published var privacyTarget: PrivacyTarget?
    func openPrivacy(_ target: PrivacyTarget) {
        privacyTarget = target
        manage(.privacy)
    }

    @Published var noteID: String?
    var noteToFocus: String?
    @Published var clipID: String?
    @Published var favoriteID: String?
    @Published var filesPage = FilesPage.favorites
    let diskScan = DiskScanModel()
    @Published var comparisonID: String?
    @Published var comparisonDraft = ComparisonDraft()
    @Published var fileRefreshToken = UUID()
    var comparisonProcesses: [String: Process] = [:]
    var confirmingMerge = false
    @Published var pinRequest: PinRequest?
    @Published var startVisible = false
    @Published var search = ""
    @Published var focusToken = UUID()
    @Published var highlightedCard: String?
    @Published var notice = ""
    @Published var backingUp = false
    var presentManagement: (() -> Void)?
    var presentStart: (() -> Void)?
    var presentDictation: (() -> Void)?
    var presentMusic: (() -> Void)?
    var onDictationPageVisibility: (() -> Void)?
    var dismissStart: (() -> Void)?

    init(directory: URL = AppPaths.dataDirectory, identity: LANIdentityMaterial? = nil) {
        dataDirectory = directory
        store = WorkspaceStore(directory: directory)
        commands = LauncherViewModel(store: store)
        projects = ProjectController(store: store)
        git = GitController(store: store)
        devices = DeviceController(store: store, directory: directory, identity: identity)
        sync = SyncController(store: store, devices: devices)
        clipboardMonitor = ClipboardHistoryMonitor(store: store)
        textTools.didProcess = { [weak self] flow in self?.memory.record(.recipe,flow:flow) }
        if !commands.configPath.isEmpty { store.importCommandCards(commands.commands) }
    }

    func updateSidebar(_ change: (inout SidebarLayout) -> Void) {
        registry.updateSidebar(change)
    }

    func moveRows(in group: SidebarGroup, from source: IndexSet, to destination: Int) {
        registry.moveRows(in: group, from: source, to: destination)
    }

    func manage(_ section: ManagementSection, objectID: String? = nil) {
        if section == .planner, planner.page == .voice {
            planner.page = .today
            manage(.journal)
            return
        }
        self.section = section
        switch section {
        case .commands:
            if let objectID {
                commands.searchText = ""
                commands.selectedCommand = commands.commands.first { $0.id == objectID }
            }
        case .handoff: handoff.highlightedFlow = objectID
        case .projects: projects.selection = objectID ?? projects.selection; projects.page = "工程入口"
        case .git: git.selection = objectID ?? git.selection
        case .devices:
            if objectID == "sync" { devices.page = "配置同步" }
            else if objectID == "active" { devices.page = "传输任务" }
            else if let objectID { devices.selection = objectID; devices.page = "已配对设备" }
        case .notes: noteID = objectID ?? noteID
        case .clipboard: clipID = objectID ?? clipID
        case .files:
            if let objectID { filesPage = .favorites; favoriteID = objectID }
        default: break
        }
        presentManagement?()
    }

    func manage(_ card: CardPlacement) {
        highlightedCard = card.id
        if card.kind == "scene" { desk.review(card.sourceID); return }
        if card.kind == "todo", let item = planner.item(card.sourceID) { planner.show(item); return }
        if card.kind == "journal" { manage(.journal); return }
        if ["planner","focus","agenda"].contains(card.kind) {
            planner.page = card.kind == "agenda" ? .calendar : .today
        }
        if card.kind == "sync" { sync.selection = card.sourceID; devices.page = "配置同步"; manage(.devices); return }
        if card.kind == "comparison" {
            comparisonID = card.sourceID; filesPage = .presets; manage(.files); return
        }
        if let definition = registry.cards[card.kind] { manage(definition.section, objectID: card.sourceID) }
        else { manage(.workspace) }
    }

    func requestPin(kind: String, id: String) { pinRequest = PinRequest(kind: kind, sourceID: id) }

    func title(for card: CardPlacement) -> String {
        switch card.kind {
        case "scene": desk.scene(card.sourceID)?.name ?? "现场已移除"
        case "todo": planner.item(card.sourceID)?.title ?? "待办已移除"
        case "assistant","planner","focus","agenda","journal": registry.cards[card.kind]?.title ?? card.kind
        case "handoff": "接力盘"
        case "handoffFlow": handoff.flows.first { $0.id == card.sourceID }?.name ?? "本机未找到工作流"
        case "shots", "imageCompare", "batch", "textTools", "music", "dictation", "activities": registry.cards[card.kind]?.title ?? card.kind
        case "device": devices.devices.first { $0.id == card.sourceID }?.name ?? "设备入口已失效"
        case "transfers": "传输状态"
        case "sync": "配置同步"
        case "project": projects.entries.first { $0.id == card.sourceID }?.title ?? "工程入口已删除"
        case "git": git.repositories.first { $0.id == card.sourceID }?.title ?? "仓库入口已删除"
        case "command": commands.commands.first { $0.id == card.sourceID }?.name ?? "命令已删除"
        case "note": store.data.notes.first { $0.id == card.sourceID }?.title ?? "便签已删除"
        case "clipboard-history": "剪贴板历史"
        case "clip": store.data.clips.first { $0.id == card.sourceID }?.title ?? "片段已删除"
        case "comparison": store.comparisonPresets.first { $0.id == card.sourceID }?.title ?? "比较预设已删除"
        case "favorite": store.data.favorites.first { $0.id == card.sourceID }?.title ?? "收藏已移除"
        default: "未知功能 · \(card.kind)"
        }
    }

    func searchableText(for card: CardPlacement) -> String {
        let content: String
        switch card.kind {
        case "command":
            let command = commands.commands.first { $0.id == card.sourceID }
            content = (command?.description ?? "") + " " + (command?.aliases ?? []).joined(separator: " ")
        case "device": content = devices.devices.first { $0.id == card.sourceID }?.address.label ?? ""
        case "project": content = projects.entries.first { $0.id == card.sourceID }?.resource?.location ?? ""
        case "git": content = git.repositories.first { $0.id == card.sourceID }?.resource.location ?? ""
        case "note": content = store.data.notes.first { $0.id == card.sourceID }?.text ?? ""
        case "clip": content = store.data.clips.first { $0.id == card.sourceID }?.text ?? ""
        case "comparison":
            let preset = store.comparisonPresets.first { $0.id == card.sourceID }
            content = preset?.searchText ?? ""
        case "favorite": content = store.data.favorites.first { $0.id == card.sourceID }?.location ?? ""
        default: content = ""
        }
        return title(for: card) + " " + content
    }

    func newNote(onScreen: Bool) {
        guard !store.isReadOnly else { return }
        let id = store.createNote()
        noteID = id
        if onScreen {
            noteToFocus = id
            highlightedCard = store.pinToActiveWorkspace(kind: "note", sourceID: id, size: .large)
            search = ""
        } else { manage(.notes, objectID: id) }
    }

    func saveDictationNote() {
        guard !store.isReadOnly, dictation.phase == .finished else { return }
        let title = String(dictation.text.prefix(24).prefix { !$0.isNewline })
        let id = store.createNote(title: title, text: dictation.text)
        manage(.notes, objectID: id)
    }

    func copy(_ entry: ClipboardEntry) {
        notice = store.copyClip(entry) ? "已复制" : "无法复制这条记录，请检查原内容。"
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        NSPasteboard.general.setString("1", forType: WorkspaceStore.ownCopyType)
        notice = "已复制"
    }

    func open(_ favorite: Favorite) {
        do {
            let url = try favorite.resolvedURL()
            if !favorite.isWeb && favorite.kind == .folder {
                NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                                        configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                    if let error { Task { @MainActor in self?.notice = error.localizedDescription } }
                }
            } else if !NSWorkspace.shared.open(url) { throw WorkspaceError.message("无法打开，请检查默认应用。") }
            if startVisible { dismissStart?() }
        } catch { notice = error.localizedDescription }
    }

    func chooseFavorites(replacing id: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = id == nil
        panel.begin { [weak self] response in
            guard let self, response == .OK else { return }
            do {
                for url in panel.urls {
                    if let id {
                        try store.relocateFavorite(id, to: url)
                    } else { favoriteID = try store.addFavorite(url: url) }
                }
            } catch { notice = error.localizedDescription }
        }
    }

    func run(_ command: LauncherCommand, fromCard cardID: String) {
        // Keep multi-field forms and their confirmations in the management window.
        if startVisible, commands.needsRunForm(command) { manage(.commands, objectID: command.id) }
        commands.run(command: command, fromCard: cardID)
    }
}
