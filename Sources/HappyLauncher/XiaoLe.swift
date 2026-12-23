import AppKit
import Combine

struct LeReceipt: Identifiable {
    let id = UUID()
    let request: String
    let message: String
    let date = Date()
}

struct LeSnapshot {
    var items: [HandoffItem] = []
    var signatures = [String]()
    var clipboard: Int?
    var windows = [String]()
    var focus: FocusBlock?
    var tasks = [PlanItem]()
    var workspace = ""
    var project:ProjectEntry?
    var flow: HandoffFlow?
    static func signature(_ item:HandoffItem) throws -> String {
        switch item.content {
        case .file:
            let url = try item.file()
            let data = try FileManager.default.attributesOfItem(atPath:url.path)
            return [url.path,String(describing:data[.systemFileNumber]),String(describing:data[.size]),
                    String((data[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)].joined(separator:"|")
        case .image(let image): return image.id.uuidString
        case .text(let value): return value
        }
    }
}

@MainActor
final class XiaoLe: ObservableObject {
    unowned let model: LauncherModel
    let voice: Dictation
    @Published var prompt = "" {
        didSet { if prompt != oldValue && !busy { invalidate() } }
    }
    @Published var area = AssistantArea.ask
    @Published var automationCategory = AutomationDesk.Category.all
    @Published var toolsCategory = ToolConnections.Category.builtin

    func navigate(to name: String) {
        guard let destination = AssistantArea.matching(name) else { return }
        switch destination {
        case .automation:
            automationCategory = switch name.leTrim {
            case "小乐技能", "技能中心": .skills
            case "自动化模板": .templates
            case "学到的操作": .learned
            default: .all
            }
        case .tools:
            toolsCategory = switch name.leTrim {
            case "插件库": .plugins
            case "应用连接器", "连接器": .links
            case "授权管理": .permissions
            default: .builtin
            }
        default: break
        }
        area = destination
    }

    // Existing planner, engine and connector entry points select the same task surface.
    var goalMode: Bool {
        get { area == .tasks }
        set { area = newValue ? .tasks : .ask }
    }
    @Published var skillQuery:String?
    @Published var knowledgeQuery:String?
    @Published var rationale = ""
    @Published var fromModel = false
    var planning: Task<Void,Never>?
    @Published var steps = [LeStep]()
    @Published var candidates = [LeCandidate]()
    @Published private(set) var snapshot = LeSnapshot()
    @Published private(set) var feedback = ""
    @Published private(set) var result = ""
    @Published private(set) var busy = false
    @Published private(set) var progress = ""
    @Published private(set) var history = [LeReceipt]()
    @Published var focus = UUID()
    @Published private(set) var localSpeech = false
    private var lastTask: String?
    private var cancelled = false
    private var runningFlow = false
    private var observing: AnyCancellable?
    var active: Bool { busy || voice.active }
    var hasPlan: Bool { !steps.isEmpty }
    var canRun: Bool { hasPlan && !active && !steps.contains(where:\.ambiguous) }

    init(_ model:LauncherModel,voice:Dictation? = nil) {
        self.model = model
        self.voice = voice ?? Dictation()
        self.voice.commandMode = true
        self.voice.microphoneBusy = { [weak model] in
            guard let model else { return true }
            return VoiceInput.shared.active || model.dictation.active || model.planner.voice.recording || model.planner.voice.requesting
        }
        self.voice.onCommand = { [weak self] text in
            guard let self else { return }
            prompt = text
            plan()
        }
        observing = self.voice.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }
    func speechAvailability() async {
        localSpeech = await LiveSpeechSupport.installed()
    }
    func speak(local: Bool) {
        guard !busy,!voice.active else { return }
        if local && !localSpeech { feedback = "请先安装普通话识别模型，或改用文字。"; return }
        invalidate()
        voice.localOnly = local
        voice.toggle()
    }
    func invalidate() {
        skillQuery=nil;knowledgeQuery=nil
        rationale = ""; fromModel = false
        steps = []; candidates = []; snapshot = LeSnapshot(); feedback = ""; result = ""; progress = ""
    }
    func clear() {
        guard !busy else { return }
        voice.cancel(); prompt = ""; invalidate(); history = []; lastTask = nil
    }
    func suggest(_ input:String) {
        guard !active else { return }
        prompt = input; plan()
    }
    func plan(now:Date = Date()) {
        guard !active else { return }
        invalidate()
        let goalText = prompt.leTrim.leStrip(#"^(?:小乐[，,\s]*)?(?:请)?(?:帮我)?"#)
        if let query=ProjectKnowledge.intent(goalText) {
            goalMode=false;knowledgeQuery=query;return
        }
        if ["技能中心","我的技能","查看技能"].contains(goalText) || !goalText.leMatch(#"^(?:运行|执行|调用|使用|打开)?技能"#).isEmpty || model.skills.items.contains(where:{$0.card.name==goalText}) {
            goalMode=false
            skillQuery=["技能中心","我的技能","查看技能"].contains(goalText) ? "技能":goalText
            return
        }
        if LinkPlanner.handles(goalText) && !goalText.leHas("提醒我","待办","记住","便签","搜索","工作流") || ["持续任务","跟进目标","持续跟进","启动目标","新建持续任务","目标：","目标:"].contains(where:{goalText.hasPrefix($0)}) {
            model.goals.plan(prompt);goalMode = true;return
        }
        if ["继续任务","继续上次的任务","查看持续任务","我的持续任务"].contains(goalText) {
            if let id = model.goals.attention?.id {model.goals.select(id)}
            goalMode = true;return
        }
        goalMode = false
        guard prompt.count <= 1200 else { feedback = "一次最多输入 1200 字。"; return }
        do {
            let parser = LeInterpreter(model:model,now:now,lastTask:lastTask)
            let values = try parser.interpret(prompt)
            try prepare(values)
            if values.contains(where:{$0.scheduledTask != nil}) {
                let n = LeAgenda.pending(model.planner,now:now).count
                rationale = "已安排 \(values.count)/\(n) 项 · 避开已知日程，每轮间隔 5 分钟。确认后写入本地日历，开始时提醒。"
            }
        } catch { feedback = error.localizedDescription }
    }
    func prepare(_ values:[LeStep]) throws {
            var state = LeSnapshot()
            state.tasks = model.planner.book.plans
            state.focus = model.planner.book.focus
            state.workspace = model.store.activeWorkspace.id
            state.windows = windowKeys()
            for step in values {
                if step.verb == .flow || step.verb == .extract {
                    state.items = try inputs(step.source)
                    if step.source == .clipboard { state.clipboard = NSPasteboard.general.changeCount }
                    if let registered = model.handoff.flows.first(where:{ $0.id == step.flow?.id }) { state.flow = registered }
                }
                if step.verb == .project && !step.target.isEmpty { state.project = model.projects.entries.first(where:{$0.id == step.target}) }
                if step.verb == .saveScene { state.items = model.handoff.selection }
            }
            state.signatures = try state.items.map(LeSnapshot.signature)
            snapshot = state; steps = values
            feedback = values.contains(where:\.ambiguous) ? "找到多个匹配项，请在计划中选一个。" : ""
    }
    func preview(_ hint:LeHint) {
        guard !active else {return}
        prompt = hint.title; invalidate()
        do {
            switch hint.action {
            case .create(var flow):
                flow.id = UUID().uuidString
                var step = LeStep(.template,flow.name)
                step.flow = flow
                try prepare([step])
            case .use(let flow):
                guard model.handoff.flows.contains(flow) else {throw WorkspaceError.message("工作流已发生变化。")}
                var step = LeStep(.flow,flow.name)
                step.flow = flow
                try prepare([step])
            case .focus(let minutes,let id):
                guard let item = model.planner.item(id),!item.done else {throw WorkspaceError.message("待办已发生变化。")}
                var step = LeStep(.start,item.title)
                step.target = item.id; step.minutes = minutes; step.quiet = model.planner.book.gentle
                try prepare([step])
            case .project(let id):
                guard let entry = model.projects.entries.first(where:{$0.id == id}) else {throw WorkspaceError.message("入口已移除。")}
                var step = LeStep(.project,entry.title,details:entry.resource?.location ?? entry.kind)
                step.target = id
                try prepare([step])
            case .scene(let id):
                guard let scene = model.desk.scene(id) else {throw WorkspaceError.message("现场已移除。")}
                var step = LeStep(.restore,scene.name)
                step.target = id
                try prepare([step])
            case .agenda: suggest("规划接下来两小时的工作"); return
            case .recap: suggest("回顾今天的工作"); return
            }
            rationale = hint.reason
        } catch { feedback = error.localizedDescription }
    }
    private func inputs(_ source:LeSource) throws -> [HandoffItem] {
        let text: String
        switch source {
        case .capture: return []
        case .tray: return model.handoff.selection
        case .clipboard: return try model.handoff.read(.general,source:"剪贴板")
        case .image:
            guard let image = model.studio.current else { throw WorkspaceError.message("没有当前图片，请先截图或打开图片。") }
            return [.init(.image(image),source.rawValue)]
        case .result: text = model.textTools.output ?? ""
        case .input: text = model.textTools.input
        case .voice: text = model.dictation.text
        }
        guard !text.isEmpty else { throw WorkspaceError.message("\(source.rawValue)为空。请更换输入。") }
        return [.init(.text(text),source.rawValue)]
    }
    private func windowKeys() -> [String] {
        model.desk.chosen.map(\.id) + model.desk.chosenPanels.map(\.key)
    }
    func inputChange(_ source:LeSource) {
        guard !busy,let index = steps.firstIndex(where:{$0.verb == .flow || $0.verb == .extract}) else { return }
        do {
            let values = try inputs(source)
            let keys = try values.map(LeSnapshot.signature)
            snapshot.items = values; snapshot.signatures = keys
            snapshot.clipboard = source == .clipboard ? NSPasteboard.general.changeCount : nil
            steps[index].source = source; feedback = ""
        } catch { feedback = error.localizedDescription }
    }
    func validation(_ step:LeStep) -> String? {
        if step.ambiguous { return "请选择具体对象" }
        if step.titleEditable && step.title.leTrim.isEmpty { return "请补充内容" }
        if step.verb == .flow,step.source != .capture,let flow = step.flow {
            do { try flow.validate(snapshot.items) } catch { return error.localizedDescription }
        }
        if step.verb == .layout && snapshot.windows.isEmpty { return "请在「现场与布局」选好窗口，再重新解析。" }
        if [.start,.rest].contains(step.verb),model.planner.book.focus != nil { return "已有计时，请先结束本轮再启动新的计时。" }
        return nil
    }
    private func preflight(_ step:LeStep) throws {
        let stale = WorkspaceError.message("目标或输入已变化，请重新解析并核对。")
        if let message = validation(step) { throw WorkspaceError.message(message) }
        if let when = step.when,when <= Date() { throw WorkspaceError.message("时间已过，请调整后再执行。") }
        if [.complete,.reopen,.reschedule,.start].contains(step.verb),!step.target.isEmpty {
            guard let stored = snapshot.tasks.first(where:{ $0.id == step.target }), model.planner.item(step.target) == stored else { throw stale }
        }
        if [.resume,.pause,.end,.extend].contains(step.verb) {
            guard let block = snapshot.focus, block == model.planner.book.focus, block.remaining(Date())>0 else { throw stale }
        }
        if let project = snapshot.project,step.verb == .project,!model.projects.entries.contains(project) { throw stale }
        if step.verb == .saveScene || step.verb == .layout {
            guard windowKeys() == snapshot.windows,model.store.activeWorkspace.id == snapshot.workspace else { throw stale }
        }
        if step.verb == .flow || step.verb == .extract || (step.verb == .saveScene && step.includeMaterials) {
            if let stored = snapshot.flow,!model.handoff.flows.contains(stored) { throw stale }
            if let count = snapshot.clipboard,NSPasteboard.general.changeCount != count { throw stale }
            if step.source != .capture {
                let items = step.source == .clipboard ? snapshot.items : try inputs(step.source)
                if step.source == .tray && items.map(\.id) != snapshot.items.map(\.id) { throw stale }
                guard try items.map(LeSnapshot.signature) == snapshot.signatures else { throw stale }
            }
        }
    }
    func cancel() {
        cancelled = true; planning?.cancel()
        if runningFlow { model.handoff.cancel() }
    }
    func execute() async {
        guard canRun else { return }
        let plan = steps, request = prompt
        busy = true; cancelled = false; feedback = ""; result = ""
        defer { busy = false; progress = ""; runningFlow = false }
        var receipts = [String]()
        do {
            guard model.memory.space == snapshot.workspace else { throw WorkspaceError.message("工作空间已切换，请重新规划。") }
            for item in plan { try preflight(item) }
            if fromModel,let focus = plan.first(where:{$0.verb == .start}),plan.contains(where:{ $0.verb == .event && ($0.when ?? .distantFuture) < Date().addingTimeInterval(Double(focus.minutes*60)) }) {
                throw WorkspaceError.message("立即专注与计划日程重叠，请调整时间。")
            }
            if fromModel || plan.contains(where:{$0.scheduledTask != nil}) {
                try LeAgenda.check(plan,planner:model.planner,now:Date())
            }
            for step in plan {
                if let id = step.scheduledTask {
                    guard let old = snapshot.tasks.first(where:{$0.id == id}),
                          LeAgenda.pending(model.planner,now:Date()).contains(old) else {
                        throw WorkspaceError.message("待办已更改或已排入日程，请重新规划。")
                    }
                }
            }
            let taskIDs = plan.filter { [.complete,.reopen,.reschedule].contains($0.verb) }.map(\.target)
            guard Set(taskIDs).count == taskIDs.count else { throw WorkspaceError.message("一次计划只能修改同一条待办一次。") }
            for (index,item) in plan.enumerated() {
                if cancelled { throw CancellationError() }
                progress = "第 \(index+1)/\(plan.count) 步 · " + item.verb.rawValue
                let outcome = try await run(item)
                receipts.append(outcome)
            }
            steps = []; snapshot = LeSnapshot(); rationale = ""; fromModel = false
        } catch {
            feedback = error is CancellationError ? "已停止。已完成的操作会保留。" : error.localizedDescription
            if !receipts.isEmpty { steps.removeFirst(receipts.count) }
        }
        result = receipts.joined(separator:"\n\n")
        if !result.isEmpty {
            history.insert(LeReceipt(request:request,message:String(result.prefix(800))),at:0)
            if history.count > 12 { history.removeLast() }
        }
    }
    func commitCandidates() {
        guard !active else { return }
        let values = candidates.filter { $0.selected && !$0.title.leTrim.isEmpty }.map {
            PlanItem(title:$0.title.leTrim,memo:"来自 \($0.origin)\n\($0.original)")
        }
        guard !values.isEmpty else { feedback = "请至少选择一条有标题的事项。"; return }
        guard model.planner.change({ $0.plans.insert(contentsOf:values,at:0) }) else { feedback = model.planner.notice; return }
        lastTask = values.count == 1 ? values.first?.id : nil
        candidates = []; feedback = ""
        result = "已创建 \(values.count) 条待办\n" + values.map { "○ "+$0.title }.joined(separator:"\n")
        history.insert(LeReceipt(request:prompt,message:result),at:0)
        history = Array(history.prefix(12))
    }
    func editFlow(_ value: HandoffFlow) {
        guard !busy else { return }
        var copy = value
        copy.id = UUID().uuidString
        if model.handoff.flows.contains(where:{$0.name == copy.name}) { copy.name += " 副本" }
        model.handoff.editing = copy
        model.manage(.handoff)
        model.desktop.close(.assistant)
    }

    private func run(_ step: LeStep) async throws -> String {
        let planner = model.planner
        let missing = WorkspaceError.message("找不到原来的目标，请重新解析。")
        switch step.verb {
        case .remember:
            if step.minutes > 0 {
                guard model.memory.update({ $0.preferred = step.minutes }) else {throw WorkspaceError.message(model.memory.error)}
                return "已记住 · 默认专注 \(step.minutes) 分钟"
            }
            try model.memory.remember(step.title)
            return "已记住 · " + step.title
        case .recall:
            let p = model.memory.profile
            var lines = p.facts.map(\.text)
            if let n = p.preferred {lines.append("默认专注 \(n) 分钟")}
            lines += p.habits.map { "\(model.memory.label($0)) · \($0.samples.count) 次" }
            if !step.title.isEmpty {lines = lines.filter { $0.localizedCaseInsensitiveContains(step.title) }}
            return lines.isEmpty ? "没有找到相关记忆。" : lines.joined(separator:"\n")
        case .task,.event:
            let value = PlanItem(title:step.title.leTrim,event:step.verb == .event,priority:step.priority,due:step.when,
                                 minutes:max(5,step.minutes),alert:step.when?.addingTimeInterval(Double(-60*step.lead)),repeatMode:step.repeatMode,project:step.target.isEmpty ? nil : step.target,scheduledTask:step.scheduledTask)
            if let id = value.project,!model.projects.entries.contains(where:{$0.id == id}) { throw missing }
            guard planner.save(value) else { throw WorkspaceError.message(planner.notice) }
            lastTask = value.id
            return "已创建\(value.event ? "日程":"待办") · \(value.title)" + (value.due.map { "\n" + $0.formatted() } ?? "")
        case .complete,.reopen,.reschedule:
            guard var item = planner.item(step.target) else { throw missing }
            if step.verb == .reschedule {
                guard let date = step.when else { throw missing }
                item.due = date; item.alert = date; item.snooze = nil; item.acknowledged = false
                guard planner.save(item) else { throw WorkspaceError.message(planner.notice) }
            } else {
                planner.toggle(item.id)
                guard planner.item(item.id)?.done != item.done else { throw WorkspaceError.message(planner.notice) }
            }
            lastTask = item.id
            return "已\(step.verb.rawValue) · " + item.title + (step.when.map { "\n"+$0.formatted() } ?? "")
        case .start,.rest:
            planner.beginFocus(minutes:step.minutes,itemID:step.linkNewTask ? lastTask : step.target.isEmpty ? nil : step.target,rest:step.verb == .rest,quiet:step.quiet)
            guard let focus = planner.book.focus else { throw WorkspaceError.message(planner.notice) }
            return "已开始\(step.verb == .rest ? "休息":"专注") \(step.minutes) 分钟 · \(focus.title)"
        case .pause,.resume,.end,.extend:
            if step.verb == .end { planner.finish(); planner.tick() }
            else if step.verb == .extend { planner.extend() }
            else {
                guard (planner.book.focus?.paused == nil) == (step.verb == .pause) else {
                    throw WorkspaceError.message("当前计时已经处于这个状态。")
                }
                planner.pause()
            }
            guard planner.book.focus != snapshot.focus else { throw WorkspaceError.message(planner.notice) }
            return "已" + step.verb.rawValue
        case .saveScene:
            let options = SceneCapture(name:step.title,next:step.details,project:step.project,materials:step.includeMaterials,
                                       remind:step.when != nil,date:step.when ?? Date())
            guard let job = model.desk.startSaving(options),let scene = await job.value else {
                throw WorkspaceError.message(model.desk.busy ? "现场正在处理中" : model.desk.status)
            }
            if let item = planner.book.plans.first(where:{ $0.scene == scene.id.uuidString }) {
                lastTask = item.id
                return model.desk.status + "\n已创建关联提醒 · " + item.title
            }
            return model.desk.status
        case .restore:
            guard let scene = model.desk.scene(step.target) else { throw missing }
            model.desk.review(step.target); model.desktop.close(.assistant)
            return "已打开「\(scene.name)」恢复预览，等待确认"
        case .layout:
            guard let tile = Tile(rawValue:step.title),!model.desk.busy else { throw missing }
            model.desk.arrange(tile)
            while model.desk.busy { try await Task.sleep(for:.milliseconds(60)) }
            return model.desk.status
        case .undo:
            guard !model.desk.busy,!model.desk.undoFrames.isEmpty || !model.desk.undoPanels.isEmpty else { throw WorkspaceError.message("没有可以撤销的布局。") }
            model.desk.undo()
            while model.desk.busy { try await Task.sleep(for:.milliseconds(60)) }
            return model.desk.status
        case .recap,.overview:
            if step.verb == .recap { model.memory.record(.recap) }
            return summary(step.title,recap:step.verb == .recap)
        case .note:
            guard !model.store.isReadOnly else { throw WorkspaceError.message("便签只读。") }
            model.store.createNote(title:String(step.title.prefix(25)),text:step.title)
            guard model.store.flush() else { throw WorkspaceError.message(model.store.errorMessage) }
            return "已存入便签 · " + step.title
        case .floatNote:
            guard model.store.data.notes.contains(where:{$0.id == step.target}) else { throw missing }
            model.desktop.show(.note(step.target))
            return "已打开悬浮便签"
        case .open:
            guard let page = ManagementSection(rawValue:step.target) else { throw missing }
            if page == .planner {
                planner.page = step.title.contains("日历") ? .calendar : step.title.contains("语音") ? .voice : step.title == "待办" ? .all : .today
            }
            if page == .assistant { navigate(to: step.title) }
            if page == .desk { model.desk.tab = step.title.contains("布局") ? 1:0 }
            model.desktop.close(.assistant)
            if page == .search && !page.navigationAliases.contains(where: { $0.leKey == step.title.leKey }) {
                model.presentSearch?()
            } else {
                model.manage(page)
            }
            return "已打开 · " + step.title
        case .app:
            guard let hit = model.finder.apps.first(where:{$0.id == step.target}),
                  case .app(let url,let bundle) = hit.target, Bundle(url:url)?.bundleIdentifier == bundle else { throw missing }
            let app = try await NSWorkspace.shared.openApplication(at:url,configuration:NSWorkspace.OpenConfiguration())
            return "已打开 · " + (app.localizedName ?? hit.title)
        case .project:
            guard let entry = model.projects.entries.first(where:{$0.id == step.target}),!model.projects.opening else { throw missing }
            let message: String = try await withCheckedThrowingContinuation { continuation in
                model.projects.open(entry,failure:{ continuation.resume(throwing:WorkspaceError.message($0)) }) {
                    continuation.resume(returning:"已请求打开 · " + entry.title)
                }
            }
            return message
        case .command:
            guard let command = model.commands.commands.first(where:{$0.id == step.target}) else { throw missing }
            model.manage(.commands,objectID:command.id); model.desktop.close(.assistant)
            return "已打开「\(command.name)」详情，尚未运行"
        case .search:
            model.desktop.close(.assistant); model.presentSearch?(); model.finder.text = step.title
            return "已填入搜索词 · " + step.title
        case .capture:
            let mode:ShotMode = step.title.contains("窗口") ? .window : step.title.contains("主屏") ? .screen : .region
            guard let job = model.studio.startCapture(mode),let image = await job.value else {
                throw WorkspaceError.message(model.studio.message.isEmpty ? "未完成截图" : model.studio.message)
            }
            return "已截图并贴到桌面 · " + image.dimensions
        case .tray:
            model.desktop.show(.handoff); return "已打开接力盘"
        case .template:
            guard var flow = step.flow else { throw missing }
            flow.name = step.title
            try model.handoff.save(flow)
            return model.handoff.status + "\n" + flow.summary
        case .extract:
            var materials = snapshot.items
            if step.source == .capture {
                guard let job = model.studio.startCapture(.region,forAssistant:true),let image = await job.value else { throw WorkspaceError.message("没有完成截图。") }
                materials = [.init(.image(image),"截图")]
            }
            let data = materials
            let job = Task.detached(priority:.userInitiated) { try LeExtraction.candidates(data) }
            let found = try await job.value
            guard !cancelled else { throw CancellationError() }
            candidates = found
            return "已找到 \(found.count) 条候选，尚未创建待办。"
        case .flow:
            guard let flow = step.flow,!model.handoff.busy else { throw WorkspaceError.message("请先等待当前工作流结束。") }
            var values = snapshot.items
            if step.source == .capture {
                guard let job = model.studio.startCapture(.region,forAssistant:true),let image = await job.value else {
                    throw WorkspaceError.message(model.studio.message.isEmpty ? "未完成截图" : model.studio.message)
                }
                values = [.init(.image(image),"截图")]
            }
            if cancelled { throw CancellationError() }
            try flow.validate(values)
            guard let job = model.handoff.startRun(flow,input:values) else { throw WorkspaceError.message(model.handoff.status) }
            runningFlow = true
            let ok = await job.value
            runningFlow = false
            guard ok else { throw WorkspaceError.message(model.handoff.status) }
            if flow.destination == .todo { lastTask = planner.book.plans.first?.id }
            if flow.destination == .device { model.desktop.close(.assistant) }
            let preview = flow.destination == .tray ? model.handoff.selection.prefix(4).map(\.label).joined(separator:"\n") : ""
            return model.handoff.status + (preview.isEmpty ? "" : "\n"+preview)
        }
    }

    func summary(_ title:String, recap:Bool, now:Date = Date()) -> String {
        let cal = Calendar.current
        let today = cal.startOfDay(for:now)
        let start = title == "明天" ? cal.date(byAdding:.day,value:1,to:today)! : today
        let period = cal.dateInterval(of:title == "本周" ? .weekOfYear:.day,for:start)!
        func inside(_ d:Date?) -> Bool { d.map { $0 >= period.start && $0 < period.end } ?? false }
        let plans = model.planner.ordered
        let finished = plans.filter { inside($0.completed) }
        let pending = plans.filter { !$0.done && (recap || inside($0.due ?? $0.fire) || title == "今天" && ($0.due ?? $0.fire ?? .distantPast) < start) }
        var lines = [title]
        if recap {
            let sessions = model.planner.book.log.filter { inside($0.date) }
            lines.append("专注 \(sessions.count) 轮 · \(sessions.reduce(0){$0+$1.seconds}/60) 分钟")
            lines.append("今日完成 \(finished.count) 项")
            lines += finished.map { "✓ " + $0.title }
        }
        lines.append("未完成 \(pending.count) 项")
        lines += pending.map { "○ " + $0.title + (($0.due ?? $0.fire).map { " · "+$0.formatted() } ?? "") }
        if recap {
            let saved = model.desk.scenes.filter { inside($0.saved) }
            lines.append("保存现场 \(saved.count) 个")
            lines += saved.map { "· " + $0.name + ($0.next.isEmpty ? "" : " → "+$0.next) }
        }
        return lines.joined(separator:"\n")
    }
}


extension XiaoLe {
    func ask(_ request:LeCloudRequest,transport:@escaping @Sendable (LeCloudRequest) async throws -> Data = LeCloud.send) {
        guard !active else { return }
        invalidate()
        guard request == LeCloudRequest(self,facts:request.facts,tasks:request.tasks,now:request.created),
              !request.model.isEmpty,!request.prompt.isEmpty,request.prompt.count<=1200 else {
            feedback = "请求内容或模型设置有变化，请重新核对。"; return
        }
        busy = true; progress = "正在请 OpenAI 规划…"; cancelled = false
        planning = Task {
            defer { busy = false; progress = ""; planning = nil }
            do {
                try Task.checkCancellation()
                let data = try await transport(request)
                try Task.checkCancellation()
                guard request == LeCloudRequest(self,facts:request.facts,tasks:request.tasks,now:request.created) else {
                    throw WorkspaceError.message("规划期间上下文已变化，请重新生成。")
                }
                let (reason,values) = try LeCloud.decode(data)
                guard !values.isEmpty else {feedback = reason.isEmpty ? "请再补充一下目标。" : reason; return}
                try prepare(values)
                fromModel = true
                rationale = "OpenAI · "+request.model+" · "+reason
            } catch {
                if Task.isCancelled { feedback = "已停止等待模型结果。已发送的请求无法收回。" }
                else if let known = error as? WorkspaceError {feedback = known.localizedDescription}
                else {feedback = "网络请求失败，请检查网络或使用本机规划。"}
            }
        }
    }
}
