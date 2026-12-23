import AppKit
import Combine

struct SceneMaterial: Identifiable, Codable, Sendable {
    var id = UUID()
    let source: String
    let name: String
    var text: String?
    var file: FileReference?
    var modified: Date?
    var bytes: Int?
    var inode: UInt64?
    init(_ value: HandoffItem, in folder: URL) throws {
        source = value.source; name = value.label
        switch value.content {
        case .text(let content): text = content
        case .file(let ref):
            let url = try ref.resolvedURL()
            file = ref
            let info = try FileManager.default.attributesOfItem(atPath:url.path)
            modified = info[.modificationDate] as? Date
            bytes = (info[.size] as? NSNumber)?.intValue
            inode = (info[.systemFileNumber] as? NSNumber)?.uint64Value
        case .image(let image): try VaultRecord(imageURL(folder)).write(image.encoded())
        }
    }
    func imageURL(_ folder:URL) -> URL { folder.appendingPathComponent(id.uuidString+".png") }
    func issue(in folder: URL) -> String? {
        if let file {
            guard let url = try? file.resolvedURL(),
                  let info = try? FileManager.default.attributesOfItem(atPath:url.path) else { return "引用失效" }
            if modified != info[.modificationDate] as? Date || bytes != (info[.size] as? NSNumber)?.intValue ||
                inode != (info[.systemFileNumber] as? NSNumber)?.uint64Value { return "原件已变化" }
        } else if text == nil && !VaultRecord(imageURL(folder)).exists() { return "图片已失效" }
        return nil
    }
    func restore(in folder: URL) throws -> HandoffItem {
        if let error = issue(in:folder) { throw WorkspaceError.message(name + " · " + error) }
        if let file { return .init(.file(file),source) }
        if let text { return .init(.text(text),source) }
        return .init(.image(try ToolImage.load(VaultRecord(imageURL(folder)).read(), name: name)),source)
    }
}

struct WorkScene: Codable, Identifiable, Sendable {
    var id = UUID()
    var name: String
    var next: String
    var saved = Date()
    var workspace: String?
    var project: String?
    var notes: [String:DeskFrame] = [:]
    var windows = [WindowStamp]()
    var materials = [SceneMaterial]()
    var comparison: ComparisonPreset?
}
struct SceneCapture: Identifiable {
    var id = UUID()
    var name = ""
    var next = ""
    var project: String?
    var workspace = true
    var notes = true
    var materials = false
    var comparison = false
    var remind = false
    var date = Date().addingTimeInterval(3600)
}
struct SceneReview: Identifiable {
    let scene: WorkScene
    var id: UUID { scene.id }
}

@MainActor
final class WorkDesk: ObservableObject {
    unowned let model: LauncherModel
    @Published private(set) var scenes = [WorkScene]()
    @Published var capture: SceneCapture?
    @Published var reviewing: SceneReview?
    @Published var picked = Set<String>()
    @Published var status = ""
    @Published var display = ""
    @Published var selectedPanels = Set<FloatingID>()
    @Published private(set) var undoPanels = [FloatingID:CGRect]()
    var localPanels: [FloatingID] {
        model.desktop.panels.compactMap { key,panel -> FloatingID? in
            guard panel.isVisible, key.minimum != nil else { return nil }
            return key
        }.sorted { $0.key < $1.key }
    }
    var chosenPanels: [FloatingID] { localPanels.filter(selectedPanels.contains) }
    var count: Int { chosen.count + chosenPanels.count }
    func panelName(_ id:FloatingID) -> String {
        if case .note(let key) = id { return model.store.data.notes.first { $0.id == key }?.title ?? id.title }
        if case .picture(let key) = id { return model.studio.history.first { $0.id == key }?.name ?? id.title }
        return id.title
    }
    @Published private(set) var busy = false
    @Published private(set) var undoFrames: [(LiveWindow,CGRect)] = []
    @Published var tab = 0
    private var unreadable = false
    var index: URL { model.dataDirectory.appendingPathComponent("work-scenes.json") }
    func folder(_ id: UUID) -> URL { model.dataDirectory.appendingPathComponent("scene-images").appendingPathComponent(id.uuidString) }
    init(_ model: LauncherModel) {
        self.model = model
        if VaultRecord(index).exists() {
            do { scenes = try JSONDecoder().decode([WorkScene].self,from:VaultRecord(index).read()) }
            catch { unreadable = true; status = "现场索引无法读取，已保护原文件。" }
        }
    }
    var chosen: [LiveWindow] { model.projects.windows.filter { picked.contains($0.id) } }
    func scene(_ id:String) -> WorkScene? { scenes.first { $0.id.uuidString == id } }
    func write(_ values:[WorkScene]) throws {
        guard !unreadable,!model.store.isReadOnly else { throw WorkspaceError.message("工作现场只读。") }
        try VaultRecord(index).write(JSONEncoder().encode(values))
        scenes = values; model.objectWillChange.send()
    }
    func scan() {
        model.projects.refreshInBackground { [weak self] in
            guard let self else { return }
            picked.formIntersection(model.projects.windows.map(\.id))
        }
    }
    func review(_ id: String) {
        guard let value = scene(id) else { status = "现场已移除"; return }
        model.manage(.desk); tab = 0; reviewing = SceneReview(scene:value); scan()
    }
    func save(_ options: SceneCapture) { _ = startSaving(options) }
    func startSaving(_ options: SceneCapture) -> Task<WorkScene?,Never>? {
        guard !busy else { return nil }
        let name = options.name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty else { status = "请输入现场名称。"; return nil }
        var scene = WorkScene(name:name,next:options.next,workspace:options.workspace ? model.store.activeWorkspace.id : nil,
                              project:options.project)
        let screens = DeskScreen.displays
        if options.notes {
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            for (key,panel) in model.desktop.panels where panel.isVisible {
                if case .note(let id) = key { scene.notes[id] = DeskFrame(DeskScreen.flip(panel.frame,at:top),screens:screens) }
            }
        }
        if options.comparison { scene.comparison = try? model.comparisonDraft.preset() }
        let selected = chosen, materials = options.materials ? model.handoff.selection : []
        let folder = folder(scene.id)
        busy = true; status = "正在保存现场…"
        let snapshot = scene
        return Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority:.userInitiated) {
                    var value = snapshot
                    for win in selected {
                        guard let rect = WindowLayout.frame(win.element),let frame = DeskFrame(rect,screens:screens) else { continue }
                        value.windows.append(WindowStamp(id:win.id,bundle:win.appBundleID,name:win.appName,title:win.title,document:win.document,frame:frame))
                    }
                    if !materials.isEmpty {
                        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                        value.materials = try materials.map { try SceneMaterial($0,in:folder) }
                    }
                    return value
                }.value
                try write([result] + scenes)
                capture = nil; tab = 0
                status = "已保存 \(name) · \(result.windows.count) 个窗口 · \(result.materials.count) 项材料"
                if result.windows.count < selected.count { status += " · \(selected.count-result.windows.count) 个窗口不可读" }
                if options.remind {
                    let task = PlanItem(title:options.next.isEmpty ? "继续 "+name : options.next,
                                        due:options.date,alert:options.date,scene:result.id.uuidString)
                    if !model.planner.save(task) { status += " · 待办未保存" }
                }
            return result
            } catch { try? FileManager.default.removeItem(at:folder); status = error.localizedDescription; return nil }
        }
    }
    func remove(_ value:WorkScene) {
        do {
            try write(scenes.filter { $0.id != value.id })
            let key = value.id.uuidString
            model.store.update { $0.cards.removeAll { $0.kind == "scene" && $0.sourceID == key } }
            model.planner.change { book in
                for i in book.plans.indices where book.plans[i].scene == key { book.plans[i].scene = nil }
            }
            for item in value.materials where item.file == nil && item.text == nil {
                try VaultRecord(item.imageURL(folder(value.id))).remove()
            }
            try? FileManager.default.removeItem(at: folder(value.id))
            status = "已删除现场，原文件和待办均保留"
        } catch { status = error.localizedDescription }
    }
    func restore(_ scene:WorkScene, layout:Bool, materials:Bool, notes:Bool, workspace:Bool, comparison:Bool) {
        guard !busy else { return }
        let displays = DeskScreen.displays
        var messages = [String]()
        if workspace, let id = scene.workspace {
            if model.store.data.workspaces.contains(where: { $0.id == id }), !model.store.isReadOnly {
                model.store.update { $0.activeWorkspaceID = id }; messages.append("已切换工作空间")
            } else { messages.append("工作空间不可用") }
        }
        if comparison, let pair = scene.comparison {
            if (try? pair.left.resolvedURL()) != nil && (try? pair.right.resolvedURL()) != nil {
                model.comparisonDraft = ComparisonDraft(title:pair.title,mode:pair.mode,left:pair.left,right:pair.right,ancestor:pair.ancestor,outputPath:pair.outputPath)
                model.filesPage = .compare; messages.append("已填入比较参数")
            } else { messages.append("比较路径失效") }
        }
        if layout || notes { undoPanels = [:]; undoFrames = [] }
        if notes {
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            var count = 0
            for (id,place) in scene.notes where model.store.data.notes.contains(where: { $0.id == id }) {
                guard let rect = place.resolved(displays) else { continue }
                if let panel = model.desktop.panels[.note(id)],panel.isVisible { undoPanels[.note(id)] = panel.frame }
                model.desktop.show(.note(id))
                model.desktop.panels[.note(id)]?.setFrame(DeskScreen.flip(rect,at:top),display:true); count += 1
            }
            messages.append("便签 \(count)/\(scene.notes.count)")
        }
        var targets = [(LiveWindow,CGRect)](), seen = Set<String>()
        if layout {
            for stamp in scene.windows {
                guard let window = stamp.match(model.projects.windows),seen.insert(window.id).inserted,
                      let target = stamp.frame.resolved(displays) else { continue }
                targets.append((window,target))
            }
            if targets.count < scene.windows.count { messages.append("跳过 \(scene.windows.count-targets.count) 个未匹配窗口") }
        }
        reviewing = nil; busy = true; status = "正在恢复现场…"
        let folder = folder(scene.id)
        Task {
            defer { busy = false }
            if materials && !scene.materials.isEmpty {
                let recovered = await Task.detached { scene.materials.compactMap { try? $0.restore(in:folder) } }.value
                do {
                    if !recovered.isEmpty { try model.handoff.insert(recovered,onlyNew:true) }
                    messages.append("接力材料 \(recovered.count)/\(scene.materials.count)")
                } catch { messages.append(error.localizedDescription) }
            }
            if !targets.isEmpty { messages.append(await apply(targets)) }
            if !messages.isEmpty,scene.workspace == model.memory.space { model.memory.record(.scene,scene:scene.id.uuidString) }
            status = messages.isEmpty ? "没有选择可恢复的内容" : messages.joined(separator:" · ")
        }
    }
    func arrange(_ tile:Tile) {
        guard !busy,count > 0, let screen = DeskScreen.displays.first(where:{ $0.id == display }) ?? DeskScreen.displays.first else { return }
        let list = chosen, panels = chosenPanels, total = count
        guard tile == .grid || total == 1 else { status = "单个窗口可选分屏，多个窗口请用平铺。"; return }
        let targets = list.enumerated().map { ($1,tile.frame(in:screen.bounds,index:$0,count:total)) }
        undoPanels = [:]; undoFrames = []
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        for (i,id) in panels.enumerated() {
            guard let panel = model.desktop.panels[id] else { continue }
            let rect = tile.frame(in:screen.bounds,index:list.count+i,count:total)
            undoPanels[id] = panel.frame
            panel.setFrame(DeskScreen.flip(rect,at:top),display:true)
        }
        let prefix = panels.isEmpty ? "" : "已调整 \(panels.count) 个悬浮窗"
        if targets.isEmpty { status = prefix; return }
        busy = true
        Task {
            let external = await apply(targets)
            status = prefix.isEmpty ? external : prefix + " · " + external
            busy = false
        }
    }
    func undo() {
        guard !busy else { return }
        for (id,frame) in undoPanels { model.desktop.panels[id]?.setFrame(frame,display:true) }
        undoPanels = [:]
        guard !undoFrames.isEmpty else { status = "已还原悬浮窗布局"; return }
        busy = true
        let targets = undoFrames
        Task { status = await apply(targets); undoFrames = []; busy = false }
    }
    private func apply(_ targets:[(LiveWindow,CGRect)]) async -> String {
        let result = await Task.detached(priority:.userInitiated) {
            var undo = [(LiveWindow,CGRect)](), count = 0
            for (window,frame) in targets {
                guard let before = WindowLayout.frame(window.element) else { continue }
                if WindowLayout.set(window.element,frame:frame) { count += 1 }
                undo.append((window,before))
            }
            return (undo,count)
        }.value
        undoFrames = result.0
        return "已核实布局 \(result.1)/\(targets.count)" + (result.1 == targets.count ? "" : " · 部分窗口已关闭、全屏或有尺寸限制")
    }
}
