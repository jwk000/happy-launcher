import AppKit
import Combine
import UniformTypeIdentifiers

struct HandoffDraft: Identifiable, Sendable {
    let id = UUID()
    let items: [HandoffItem]
    static func discard(_ folder: URL) {
        guard let vault = try? EncryptedVault.open(folder.deletingLastPathComponent().deletingLastPathComponent()) else { return }
        try? vault.transaction {
            for i in 1...LANFileRules.maximumFiles {
                for name in ["文字-\(i).txt", "图片-\(i).png"] {
                    try vault.remove(VaultRecord(folder.appendingPathComponent(name)).name)
                }
            }
        }
    }
    func stage(under directory: URL) throws -> (urls:[URL], folder:URL?) {
        _ = try HandoffItem.checked(items)
        var folder: URL?
        do {
            let urls = try items.enumerated().map { i,item -> URL in
                try Task.checkCancellation()
                if item.kind.isFile {
                    let url = try item.file()
                    guard try FileKind.read(url) == .file, try url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else {
                        throw WorkspaceError.message("只能发送普通文件，请先在批量文件中压缩目录内容。")
                    }
                    return url
                }
                if folder == nil {
                    let url = directory.appendingPathComponent("handoff-outbox").appendingPathComponent(id.uuidString)
                    folder = url
                }
                let data: Data, name: String
                switch item.content {
                case .text(let value): data = Data(value.utf8); name = "文字-\(i+1).txt"
                case .image(let image): data = try image.encoded(); name = "图片-\(i+1).png"
                case .file: throw WorkspaceError.message("文件不可用。")
                }
                let url = folder!.appendingPathComponent(name)
                try VaultRecord(url).write(data)
                return url
            }
            return (urls,folder)
        } catch {
            if let folder { HandoffDraft.discard(folder) }
            throw error
        }
    }
}

@MainActor
final class HandoffCenter: ObservableObject {
    unowned let model: LauncherModel
    let directory: URL
    private var recipes: URL { directory.appendingPathComponent("handoff-flows.json") }
    @Published private(set) var items: [HandoffItem] = []
    @Published var selected = Set<UUID>()
    @Published private(set) var saved: [HandoffFlow] = []
    @Published var draft: HandoffDraft?
    @Published var status = ""
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var last: HandoffFlow?
    @Published var highlightedFlow: String?
    @Published var editing: HandoffFlow?
    private var worker: Task<[HandoffItem],Error>?
    private var cancelled = false
    private var unreadable = false
    var flows: [HandoffFlow] { saved + HandoffFlow.samples }
    var selection: [HandoffItem] { items.filter { selected.contains($0.id) } }
    init(_ model: LauncherModel, directory: URL) {
        self.model = model; self.directory = directory
        if VaultRecord(recipes).exists() {
            do {
                let values = try JSONDecoder().decode([HandoffFlow].self,from:VaultRecord(recipes).read())
                guard Set((values + HandoffFlow.samples).map(\.id)).count == values.count + HandoffFlow.samples.count else {
                    throw WorkspaceError.message("工作流标识重复。")
                }
                saved = values
            } catch { unreadable = true; status = "读取本机工作流失败，已保护原文件。\(error.localizedDescription)" }
        }
    }
    func save(_ flow: HandoffFlow, removing: Bool = false) throws {
        guard !unreadable, !model.store.isReadOnly else { throw WorkspaceError.message("当前工作空间无法保存工作流。") }
        var next = saved.filter { $0.id != flow.id }
        if !removing {
            var value = flow
            value.name = value.name.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !value.name.isEmpty, value.name.count <= 60, value.steps.count <= 16,
                  !value.steps.isEmpty || value.destination != .tray else { throw WorkspaceError.message("请填写 1–60 字名称，并设置处理步骤或去向。") }
            guard !HandoffFlow.samples.contains(where: { $0.id == value.id }),
                  !(next + HandoffFlow.samples).contains(where: { $0.name.localizedCaseInsensitiveCompare(value.name) == .orderedSame }) else {
                throw WorkspaceError.message("已有同名工作流，请更换名称。")
            }
            for step in value.steps where step.op == .text && step.rule.replaces {
                _ = try TextRule(operation:step.rule,pattern:step.pattern,replacement:step.replacement).process("")
            }
            next.insert(value,at:0)
        }
        try VaultRecord(recipes).write(JSONEncoder().encode(next))
        saved = next
        if removing {
            model.store.update { $0.cards.removeAll { $0.kind == "handoffFlow" && $0.sourceID == flow.id } }
        }
        model.objectWillChange.send()
        status = removing ? "已删除工作流" : "已保存到本机 · \(flow.name)"
    }
    func edit(_ flow: HandoffFlow, duplicate: Bool) {
        editing = duplicate ? flow.duplicate() : flow
    }
    func clear() {
        guard !busy else { return }
        items = []; selected = []; draft = nil; last = nil; status = "接力盘已清空"
    }
    func remove(_ item: HandoffItem) {
        guard !busy else { return }
        items.removeAll { $0.id == item.id }; selected.remove(item.id); status = ""
    }
    func move(_ item: HandoffItem, by offset: Int) {
        guard !busy, let i = items.firstIndex(where: { $0.id == item.id }), items.indices.contains(i+offset) else { return }
        items.swapAt(i,i+offset)
    }
    func toggle(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
    func rebind(_ item: HandoffItem) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true
        guard !busy, panel.runModal() == .OK, let url = panel.url, let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        do {
            var value = HandoffItem(.file(try FileReference(url:url)),item.source)
            value.id = item.id; items[i] = value; status = "已更新引用"
        } catch { status = error.localizedDescription }
    }
    func insert(_ values: [HandoffItem], onlyNew: Bool = false) throws {
        guard !values.isEmpty else { throw WorkspaceError.message("没有可加入的内容。") }
        items = try HandoffItem.checked(items + values)
        if onlyNew { selected = [] }
        selected.formUnion(values.map(\.id))
        status = "已加入 \(values.count) 项 · \(selection.count) 项选中"
    }
    func receive(_ values: [HandoffItem], reveal: Bool = true) {
        do { try insert(values) } catch { status = error.localizedDescription }
        if reveal { model.desktop.show(.handoff) }
    }
    func addText(_ value: String, source: String) {
        receive(value.isEmpty ? [] : [.init(.text(value),source)])
    }
    func addFiles(_ urls: [URL], source: String, reveal: Bool = true) {
        do { receive(try HandoffItem.files(urls,source:source),reveal:reveal) }
        catch { status = error.localizedDescription; if reveal { model.desktop.show(.handoff) } }
    }
    func choose() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps:true)
        if panel.runModal() == .OK { addFiles(panel.urls,source:"Finder",reveal:false) }
    }
    func clip(_ entry: ClipboardEntry) throws -> HandoffItem {
        if let image = entry.image {
            guard let bytes = model.store.clipboardImageData(image) else { throw WorkspaceError.message("图片已失效。") }
            return .init(.image(try ToolImage.load(bytes,name:entry.title)),"剪贴板")
        }
        return .init(.text(entry.text),"剪贴板")
    }
    func read(_ board: NSPasteboard, source: String) throws -> [HandoffItem] {
        let types = (board.types ?? []) + (board.pasteboardItems ?? []).flatMap(\.types)
        guard Set(types.map(\.rawValue)).isDisjoint(with:WorkspaceStore.ignoredClipboardTypes) else {
            throw WorkspaceError.message("此内容带有私密或临时标记，未加入。")
        }
        let input = SelectionInput.read(board)
        if !input.files.isEmpty { return try HandoffItem.files(input.files.map { URL(fileURLWithPath:$0) },source:source) }
        if let data = board.data(forType:.png) ?? board.data(forType:.tiff) {
            return [.init(.image(try ToolImage.load(data,name:"图片")),source)]
        }
        let value = input.text.isEmpty ? board.string(forType:.URL) ?? "" : input.text
        guard !value.isEmpty else { throw WorkspaceError.message("没有可接力的文字、图片或文件。") }
        return [.init(.text(value),source)]
    }
    func paste(reveal: Bool = false) {
        do { receive(try read(.general,source:"剪贴板"),reveal:reveal) }
        catch { status = error.localizedDescription; if reveal { model.desktop.show(.handoff) } }
    }

    func run(_ flow: HandoffFlow, input: [HandoffItem]? = nil, preview: Bool = false) {
        _ = startRun(flow,input:input,preview:preview)
    }
    func startRun(_ flow: HandoffFlow, input: [HandoffItem]? = nil, preview: Bool = false) -> Task<Bool,Never>? {
        guard !busy else { return nil }
        let values = input ?? selection
        do { try flow.validate(values) } catch { status = error.localizedDescription; return nil }
        let space = model.memory.space
        busy = true; cancelled = false; progress = 0; last = flow
        status = "准备 · \(flow.name)"
        return Task {
            defer { busy = false; worker = nil }
            var output = values
            do {
                for (i,step) in flow.steps.enumerated() {
                    if cancelled { throw CancellationError() }
                    status = "\(i+1) / \(flow.steps.count) · \(step.title)"
                    let current = output
                    let task = Task.detached(priority:.userInitiated) { try step.apply(current) }
                    worker = task
                    do { output = try await task.value }
                    catch {
                        if cancelled { throw CancellationError() }
                        throw WorkspaceError.message("第 \(i+1) 步 · \(step.title) · \(error.localizedDescription)")
                    }
                    progress = Double(i+1)/Double(flow.steps.count+1)
                }
                if cancelled { throw CancellationError() }
                if preview {
                    if !flow.steps.isEmpty { try insert(output,onlyNew:true) }
                    status = "预览完成 · \(output.count) 项，未执行「\(flow.destination.rawValue)」"
                } else {
                    try deliver(output,to:flow.destination)
                    if space == model.memory.space { model.memory.delivered(flow,input:values.map(\.id),output:output.map(\.id)) }
                }
                progress = 1
                return true
            } catch is CancellationError { status = "已停止，保留原内容" }
            catch { status = error.localizedDescription }
            return false
        }
    }
    func cancel() { cancelled = true; worker?.cancel() }
    func route(_ destination: HandoffDestination) {
        run(.init(name:destination.rawValue,destination:destination))
    }
    func shortcut(_ flow: HandoffFlow) {
        model.desktop.show(.handoff)
        run(flow)
    }
    func deliver(_ values: [HandoffItem], to target: HandoffDestination) throws {
        try target.check(values.map(\.kind))
        let text = values.compactMap { if case .text(let s) = $0.content { return s }; return nil }.joined(separator:"\n")
        let urls = try values.filter(\.kind.isFile).map { try $0.file() }
        status = "已完成 · \(target.rawValue)"
        switch target {
        case .tray: try insert(values,onlyNew:true)
        case .copy:
            let board = NSPasteboard.general
            if !urls.isEmpty {
                board.clearContents()
                if !board.writeObjects(urls as [NSURL]) { throw WorkspaceError.message("复制文件失败。") }
            } else if case .image(let image) = values[0].content {
                model.studio.copy(image); status = model.studio.message
            } else { model.copy(text) }
        case .todo:
            guard !text.isEmpty else { throw WorkspaceError.message("没有可以写入待办的文字。") }
            let first = String(text.prefix(60).prefix { !$0.isNewline })
            let item = PlanItem(title:first.isEmpty ? "查看处理结果" : first,memo:text)
            guard model.planner.save(item) else { throw WorkspaceError.message(model.planner.notice) }
            status = "已创建待办 · " + item.title
        case .note:
            guard !model.store.isReadOnly, !text.isEmpty else { throw WorkspaceError.message("内容为空或便签只读。") }
            let id = model.store.createNote(title:String(text.prefix(30).prefix(while:{ !$0.isNewline })),text:text)
            model.manage(.notes,objectID:id)
            if !model.store.flush() { throw WorkspaceError.message(model.store.errorMessage) }
        case .text:
            guard text.utf8.count <= TextRule.limit else { throw WorkspaceError.message("文字合计超过 4 MiB。") }
            model.textTools.receive(text); model.manage(.textTools)
        case .image: model.studio.select(try values[0].image()); model.manage(.shots)
        case .pin: model.studio.pin(try values[0].image())
        case .compare:
            let images = try values.map { try $0.image() }
            model.studio.left = images[0]; model.studio.right = images[1]; model.manage(.imageCompare)
        case .files:
            let kind = try FileKind.read(urls[0])
            guard try FileKind.read(urls[1]) == kind else { throw WorkspaceError.message("请选择两个目录或两个文件。") }
            model.comparisonDraft = try ComparisonDraft(mode:kind == .folder ? .folders : .files,
                                                        left:FileReference(url:urls[0]),right:FileReference(url:urls[1]))
            model.filesPage = .compare; model.manage(.files); status = "已填入比较对象，等待操作"
        case .batch:
            guard !model.batch.busy else { throw WorkspaceError.message("请等待批量任务结束。") }
            model.batch.add(urls); model.manage(.batch); status = "已加入批量列表，等待预览"
        case .command:
            model.commands.receive(CommandInput(text:text,files:urls.map(\.path)))
            model.manage(.commands); status = "已填入参数，尚未执行命令"
        case .device:
            guard !model.store.isReadOnly else { throw WorkspaceError.message("工作空间为只读。") }
            for url in urls where try FileKind.read(url) == .folder { throw WorkspaceError.message("暂不直接发送目录，请先压缩。") }
            draft = HandoffDraft(items:values); status = "请选择已配对设备，确认后才发送"
            model.desktop.close(.handoff)
            model.manage(.handoff)
        }
    }

    func prepare(_ transfer: HandoffDraft, to peer: String) {
        let devices = model.devices
        guard !busy, transfer.id == draft?.id, devices.composerDeviceID == nil, devices.devices.contains(where: { $0.id == peer && $0.trusted }) else {
            status = "请先结束当前发送或检查配对状态。"; return
        }
        busy = true; cancelled = false; status = "正在生成发送清单…"
        let root = directory
        Task {
            defer { busy = false }
            do {
                let stage = try await Task.detached { try transfer.stage(under:root) }.value
                var accepted = false
                defer { if !accepted, let folder = stage.folder { HandoffDraft.discard(folder) } }
                guard !cancelled, draft?.id == transfer.id, devices.composerDeviceID == nil,
                      devices.devices.contains(where: { $0.id == peer && $0.trusted }) else { status = "已停止准备"; return }
                devices.stageFiles(stage.urls,for:peer, staged: stage.folder)
                guard devices.composerDeviceID == peer else { throw WorkspaceError.message(devices.notice) }
                devices.handoffFolder = stage.folder
                accepted = true; draft = nil
                status = "清单已交给设备与同步，等待发送确认"
                model.manage(.devices,objectID:peer)
            } catch { status = error.localizedDescription }
        }
    }
}
