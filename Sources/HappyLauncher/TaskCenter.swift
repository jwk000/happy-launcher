import SwiftUI

/// A read-only projection. Commands always go to the original owner using the original ID.
struct TaskEntry: Identifiable {
    enum Target: Hashable {
        case plan(String), goal(UUID), planReview, activity(DesktopActivity.Kind), focus(UUID)
        case pairing(String), receipt(String), review(String), transferHistory(String)
    }
    enum Source: String { case plan = "我的待办", assistant = "小乐任务", background = "后台任务" }
    enum Phase { case active, waiting, paused, finished, cancelled }
    let id: Target
    let source: Source
    let phase: Phase
    let title: String
    let detail: String
    let icon: String
    var progress: Double?
    var ended: Date?

    enum Filter: String, CaseIterable {
        case all = "全部", plan = "我的待办", assistant = "小乐任务", background = "后台任务"
        case waiting = "等待确认", paused = "已暂停", finished = "已完成", cancelled = "已取消"

        func matches(_ entry: TaskEntry) -> Bool {
            switch self {
            case .all: true
            case .plan: entry.source == .plan
            case .assistant: entry.source == .assistant
            case .background: entry.source == .background
            case .waiting: entry.phase == .waiting
            case .paused: entry.phase == .paused
            case .finished: entry.phase == .finished
            case .cancelled: entry.phase == .cancelled
            }
        }
    }
}

extension ActivityCenter {
    func entries(now: Date = Date()) -> [TaskEntry] {
        let day = model.planner, devices = model.devices
        var rows = [TaskEntry]()
        let reminders = Set(day.due.map(\.id))
        for item in day.ordered where !item.event || reminders.contains(item.id) {
            let waiting = reminders.contains(item.id)
            let label = item.done ? "已完成" : waiting ? "到期提醒" : item.priority ? "优先待办" : "待办"
            let date = item.completed ?? item.snooze ?? item.due ?? item.alert
            rows.append(.init(id: .plan(item.id), source: .plan,
                              phase: item.done ? .finished : waiting ? .waiting : .active,
                              title: item.title, detail: label + (date.map { " · " + $0.formatted() } ?? ""),
                              icon: item.done ? "checkmark.circle" : waiting ? "bell" : "checklist", ended: item.completed))
        }
        if !model.assistant.active && (model.assistant.hasPlan || !model.assistant.candidates.isEmpty) {
            rows.append(.init(id: .planReview, source: .assistant, phase: .waiting, title: "问小乐",
                              detail: "查看本次会话中尚未确认的计划", icon: "sparkles"))
        }
        for job in model.goals.jobs {
            let phase: TaskEntry.Phase = switch job.state {
            case .finished: .finished
            case .cancelled: .cancelled
            case .paused: .paused
            default: job.state.needsUser ? .waiting : .active
            }
            let type = job.engine == nil ? "持续任务" : "智能执行"
            let step = job.state.terminal ? job.updated.formatted() : job.current?.label ?? ""
            rows.append(.init(id: .goal(job.id), source: .assistant, phase: phase, title: job.title,
                              detail: [type, job.state.rawValue, step].joined(separator: " · "),
                              icon: job.engine == nil ? "point.3.connected.trianglepath.dotted" : "cpu",
                              progress: job.state.terminal ? nil : job.progress, ended: job.state.terminal ? job.updated : nil))
        }
        // The compact desktop feed combines timers, reminders and recordings. Here each is addressable.
        if let block = day.book.focus {
            rows.append(.init(id: .focus(block.id), source: .background, phase: block.end == nil ? .paused : .active,
                              title: block.title, detail: (block.end == nil ? "已暂停 · " : "计时 · ") + block.clock(now),
                              icon: "timer", progress: block.fraction(now)))
        }
        if let block = day.book.finished {
            rows.append(.init(id: .focus(block.id), source: .background, phase: .waiting, title: block.title,
                              detail: "计时结束", icon: "timer"))
        }
        for item in desktopItems(includeGoals: false) {
            var phase = TaskEntry.Phase.active
            switch item.id {
            case .planner: if !day.voice.recording { continue }
            case .goal: continue
            case .voice: if model.dictation.phase == .awaitingUpload { phase = .waiting }
            case .transfer(let id):
                if let transfer = devices.jobs[id], transfer.canResume, !devices.isRenewing(transfer) { phase = .paused }
            default: break
            }
            rows.append(.init(id: .activity(item.id), source: item.id == .assistant ? .assistant : .background,
                              phase: phase, title: item.title, detail: item.status, icon: item.icon, progress: item.progress))
        }
        for request in devices.pairRequests where !request.accepted && request.expires > now {
            rows.append(.init(id: .pairing(request.id), source: .background, phase: .waiting, title: request.name,
                              detail: "设备配对 · 等待核对", icon: "link"))
        }
        for request in devices.receiveRequests {
            rows.append(.init(id: .receipt(request.id), source: .background, phase: .waiting, title: "文件接收请求",
                              detail: "查看文件清单后决定是否接收", icon: "tray.and.arrow.down"))
        }
        for pending in model.sync.state.pending {
            let name = devices.devices.first { $0.id == pending.peer }?.name ?? "配对设备"
            rows.append(.init(id: .review(pending.id), source: .background, phase: .waiting, title: name,
                              detail: "配置同步 · 待审核 \(pending.batch.revisions.count) 项", icon: "arrow.triangle.2.circlepath"))
        }
        var seen = Set(devices.tasks.filter(\.activeOrResumable).map(\.id))
        for record in devices.history where [.completed, .cancelled].contains(record.state) && seen.insert(record.id).inserted {
            let date = record.finishedAt ?? record.createdAt
            rows.append(.init(id: .transferHistory(record.id), source: .background,
                              phase: record.state == .completed ? .finished : .cancelled, title: record.deviceName,
                              detail: "文件传输 · " + record.state.rawValue + " · " + date.formatted(),
                              icon: record.outgoing ? "paperplane" : "tray.and.arrow.down", ended: date))
        }
        return rows.sorted {
            if ($0.phase == .waiting) != ($1.phase == .waiting) { return $0.phase == .waiting }
            return ($0.ended ?? .distantFuture) > ($1.ended ?? .distantFuture)
        }
    }

    func open(_ target: TaskEntry.Target) {
        switch target {
        case .planReview:
            model.assistant.area = .ask
            model.manage(.assistant)
        case .plan(let id):
            if let item = model.planner.item(id) { model.planner.show(item) }
        case .goal(let id):
            guard model.goals.jobs.contains(where: { $0.id == id }) else { return }
            model.goals.openTask(id)
            model.manage(.assistant)
        case .activity(let id): model.openActivity(id)
        case .focus: model.manage(.planner)
        case .pairing: model.devices.page = "附近设备"; model.manage(.devices)
        case .receipt: model.manage(.devices, objectID: "active")
        case .review(let id):
            guard let item = model.sync.state.pending.first(where: { $0.id == id }) else { return }
            model.sync.selection = item.peer
            model.sync.page = "待审核"
            model.manage(.devices, objectID: "sync")
        case .transferHistory: model.devices.page = "历史记录"; model.manage(.devices)
        }
    }
}

struct GoalActions: View {
    @ObservedObject var hub: GoalCenter
    let id: UUID
    @State private var cancelling = false

    var body: some View {
        if let job = hub.active.first(where: { $0.id == id }) {
            if job.state == .paused || job.state == .blocked {
                if job.current?.op != .intelligent || hub.model.engine.authorized(id) {
                    Button(job.state == .paused ? "继续" : "重试") { hub.change(id, to: .running) }
                        .disabled(hub.working == id)
                }
            } else {
                Button("暂停") { hub.change(id, to: .paused) }
            }
            Button("取消…") { cancelling = true }
                .confirmationDialog("取消「\(job.title)」？已生成的内容会保留。", isPresented: $cancelling, titleVisibility: .visible) {
                    Button("取消任务", role: .destructive) { hub.change(id, to: .cancelled) }
                }
        }
    }
}

struct TaskDashboard: View {
    let model: LauncherModel
    @ObservedObject var activities: ActivityCenter
    @State private var filter = TaskEntry.Filter.all
    @State private var query = ""

    var body: some View {
        let entries = activities.entries()
        let waiting = entries.filter { $0.phase == .waiting }.count
        let visible = entries.filter {
            filter.matches($0) && (query.leTrim.isEmpty || ($0.title + " " + $0.detail + " " + $0.source.rawValue).localizedStandardContains(query.leTrim))
        }
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                LauncherHeading(title: "任务中心", icon: "checklist")
                Spacer()
                DesktopButton(model: model)
                Button("悬浮任务", systemImage: "pip.enter") { model.desktop.show(.tasks) }
                ScreenPin(model, "activities", "active")
                Button("新建小乐任务") {
                    if !model.goals.editing && model.goals.draft == nil { model.goals.begin() }
                    else { model.goals.editing = true }
                    model.assistant.area = .tasks
                    model.manage(.assistant)
                }
                NewPlanButton(planner: model.planner)
            }
            Picker("任务筛选", selection: $filter) {
                ForEach(TaskEntry.Filter.allCases, id: \.self) { option in
                    Text(option.rawValue + (option == .waiting && waiting > 0 ? " · \(waiting)" : "")).tag(option)
                }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Text("\(visible.count) 项").font(.headline).monospacedDigit()
                Text("小乐任务仅显示当前工作空间").font(.callout).foregroundStyle(.secondary)
                Spacer()
                ListFilter("查找任务或状态", text: $query, voice: false).frame(maxWidth: 215)
                Menu("更多记录") {
                    if let id = model.commands.lastRunCommandID, !model.commands.isRunning,
                       let result = model.commands.output(for: id) {
                        Button("上次命令 · " + result.status) { model.manage(.commands, objectID: id) }
                    }
                    if !model.git.busy && !model.git.notice.isEmpty {
                        Button("上次 Git · " + model.git.notice) { model.manage(.git) }
                    }
                    Button("文件传输") { model.devices.page = "历史记录"; model.manage(.devices) }
                    Button("配置同步") { model.sync.page = "变更记录"; model.manage(.devices, objectID: "sync") }
                    Button("同步审核") { model.sync.page = "待审核"; model.manage(.devices, objectID: "sync") }
                }.fixedSize()
            }
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(visible) { entry in
                        TaskLine(activities: activities, entry: entry)
                    }
                }
            }.id(filter).overlay {
                if visible.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "暂无任务" : "没有匹配的任务", systemImage: "checkmark.circle")
                }
            }
        }.padding(24)
    }
}

private struct TaskLine: View {
    let activities: ActivityCenter
    let entry: TaskEntry
    private var model: LauncherModel { activities.model }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: entry.icon).font(.title2).frame(width: 30)
                .foregroundStyle(entry.phase == .waiting ? .orange : Color.launcherAccent)
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(entry.source.rawValue + " · " + entry.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                if let progress = entry.progress { ProgressView(value: min(1, max(0, progress))) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            actions
            Button(entry.phase == .waiting ? "处理" : "查看") { activities.open(entry.id) }
        }.controlSize(.small).padding(14).launcherCard(radius: 13)
    }

    @ViewBuilder private var actions: some View {
        let day = model.planner
        switch entry.id {
        case .plan(let id):
            if let item = day.item(id), day.writable {
                if entry.phase == .waiting {
                    Button("稍后提醒") { day.respond(id, minutes: 10) }.help("10 分钟后提醒")
                    Button("知道了") { day.respond(id) }
                }
                Button(item.done ? "重新打开" : "完成") {
                    if day.item(id)?.done == item.done { day.toggle(id) }
                }
            }
        case .goal(let id): GoalActions(hub: model.goals, id: id)
        case .activity(let id): ActivityControls(model: model, id: id)
        case .focus(let id):
            if let block = day.book.focus, block.id == id {
                Button(block.end == nil ? "继续" : "暂停") { if day.book.focus?.id == id { day.pause() } }
            } else if day.book.finished?.id == id {
                Button("知道了") { if day.book.finished?.id == id { day.dismissFinish() } }
            }
        default: EmptyView()
        }
    }
}
