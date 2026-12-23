import SwiftUI
import Combine

extension Dictation {
    var active: Bool { [.recording, .awaitingUpload, .transcribing, .authorizing].contains(phase) }
    var summary: String {
        switch phase {
        case .authorizing: "等待麦克风授权"
        case .recording: String(format: "录音中 %02d:%02d", seconds / 60, seconds % 60)
        case .awaitingUpload: "等待确认上传"
        case .transcribing: localOnly ? "本机识别中…" : "Codex 转写中…"
        case .ready: "准备录音"
        case .denied: "需要麦克风权限"
        case .failed: "转写未完成"
        case .finished: "转写完成"
        }
    }
}

struct DesktopActivity: Identifiable, Equatable {
    enum Kind: Hashable { case goal(UUID), assistant, planner, handoff, batch, voice, music, command, git, sync(String), transfer(String) }
    let id: Kind
    var title: String
    var status: String
    var icon: String
    var progress: Double? = nil
}

/// Publish only the status needed by the desktop, never continuous audio levels or full logs.
@MainActor
final class ActivityCenter: ObservableObject {
    unowned let model: LauncherModel
    private var observers = Set<AnyCancellable>()

    init(model: LauncherModel) {
        self.model = model
        observe(model.planner.$book)
        observe(model.planner.$due)
        observe(model.planner.$pulse)
        observe(model.planner.voice.$recording)
        observe(model.planner.voice.$seconds)
        observe(model.assistant.voice.$phase)
        observe(model.assistant.voice.$seconds)
        observe(model.assistant.$steps)
        observe(model.assistant.$candidates)
        observe(model.assistant.$progress)
        observe(model.assistant.$busy)
        observe(model.dictation.$phase)
        observe(model.dictation.$seconds)
        observe(model.goals.$book)
        observe(model.goals.$working)
        observe(model.memory.$archive)
        model.store.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        observe(model.handoff.$selected)
        observe(model.handoff.$saved)
        observe(model.handoff.$busy)
        observe(model.handoff.$progress)
        observe(model.handoff.$status)
        observe(model.batch.$busy)
        observe(model.batch.$status)
        observe(model.batch.$progress)
        observe(model.commands.$isRunning)
        observe(model.commands.$statusText)
        observe(model.git.$busy)
        observe(model.git.$notice)
        observe(model.git.$cancelling)
        observe(model.devices.$pairRequests)
        observe(model.devices.$receiveRequests)
        observe(model.devices.$jobs)
        observe(model.devices.$relayContinuations)
        observe(model.devices.$syncSending)
        observe(model.devices.$syncReceiving)
        observe(model.sync.$busy)
        observe(model.sync.$progress)
    }

    private func observe<P: Publisher>(_ stream: P) where P.Failure == Never {
        stream.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
    }

    var items: [DesktopActivity] { desktopItems(includeGoals: true) }

    func desktopItems(includeGoals: Bool) -> [DesktopActivity] {
        var result: [DesktopActivity] = []
        let voice = model.dictation, devices = model.devices, git = model.git, commands = model.commands
        if voice.active {
            result.append(.init(id: .voice, title: "语音转文字", status: voice.summary, icon: "mic.fill"))
        }
        if model.assistant.active {
            let listening = model.assistant.voice
            let status = listening.active ? (listening.phase == .transcribing ? "正在识别语音指令" : listening.summary) : model.assistant.progress
            result.append(.init(id:.assistant,title:"小乐助手",status:status,icon:listening.active ? "mic.fill":"sparkles"))
        }
        let day = model.planner
        if day.voice.recording {
            result.append(.init(id:.planner,title:"本地录音",status:"正在记录 · \(day.voice.seconds) 秒",icon:"mic.fill"))
        } else if let item = day.due.first {
            result.append(.init(id:.planner,title:"小乐提醒",status:item.title,icon:"bell.fill"))
        } else if let block = day.book.focus {
            result.append(.init(id:.planner,title:block.title,status:(block.end == nil ? "已暂停 " : "") + block.clock(Date()),icon:"timer",progress:block.fraction(Date())))
        } else if let block = day.book.finished {
            result.append(.init(id:.planner,title:"计时结束",status:block.title,icon:"timer"))
        }
        for job in includeGoals ? model.goals.active : [] {
            result.append(.init(id:.goal(job.id),title:job.title,status:job.state.rawValue+" · "+(job.current?.label ?? ""),icon:job.state.needsUser ? "hand.raised.fill":"point.3.connected.trianglepath.dotted",progress:job.progress))
        }
        var resumable: [DesktopActivity] = []
        for job in devices.tasks where job.activeOrResumable {
            let task = DesktopActivity(id: .transfer(job.id), title: job.deviceName,
                                       status: devices.transferPhase(job) + " · \(Int(job.progress * 100))%",
                                       icon: job.outgoing ? "paperplane.fill" : "tray.and.arrow.down.fill",
                                       progress: job.progress)
            if job.state.terminal && !devices.isRenewing(job) { resumable.append(task) }
            else { result.append(task) }
        }
        if model.handoff.busy {
            result.append(.init(id:.handoff,title:"接力盘 · 工作流",status:model.handoff.status,icon:"tray.full",progress:model.handoff.progress))
        }
        if model.batch.busy {
            result.append(.init(id: .batch, title: model.batch.options.mode.rawValue, status: model.batch.status,
                                icon: "square.stack.3d.up", progress: model.batch.progress))
        }
        if commands.isRunning {
            let name = commands.commands.first { $0.id == commands.lastRunCommandID }?.name
            result.append(.init(id: .command, title: name ?? "命令", status: commands.statusText, icon: "terminal"))
        }
        if git.busy {
            let name = git.repositories.first { $0.id == git.activeID }?.title
            result.append(.init(id: .git, title: name ?? "Git", status: git.cancelling ? "正在取消…" : git.notice,
                                icon: "point.3.connected.trianglepath.dotted"))
        }
        let receiving = devices.syncReceiving.filter { !$0.value.complete }.keys
        for peer in model.sync.busy.union(devices.syncSending).union(receiving).sorted() {
            let name = devices.devices.first { $0.id == peer }?.name
            result.append(.init(id: .sync(peer), title: name ?? "配对设备", status: "配置同步中",
                                icon: "arrow.triangle.2.circlepath", progress: model.sync.progress[peer]))
        }
        let player = model.music.player
        if player.current != nil, player.audio.playing || player.generation != nil {
            result.append(.init(id: .music, title: player.title, status: player.generation ?? "正在播放", icon: "headphones"))
        }
        return result + resumable
    }
}

struct ActivityList: View {
    let model: LauncherModel
    @ObservedObject var activities: ActivityCenter
    var compact = false

    var body: some View {
        let items = activities.items
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if items.isEmpty {
                    Label("暂无进行中的任务", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary).padding(.vertical, 12)
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: item.icon).foregroundStyle(Color.launcherAccent).frame(width: 24)
                            Text(item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("查看") { model.openActivity(item.id) }
                        }
                        Text(item.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        if let progress = item.progress { ProgressView(value: min(1, max(0, progress))) }
                        HStack { ActivityControls(model: model, id: item.id) }.controlSize(.small)
                    }
                    .padding(12).launcherCard(radius: 12)
                }
                if !compact {
                    if let id = model.commands.lastRunCommandID, !model.commands.isRunning,
                       let result = model.commands.output(for: id) {
                        Button("上次命令 · " + result.status) { model.manage(.commands, objectID: id) }
                            .lineLimit(2)
                    }
                    if !model.git.busy && !model.git.notice.isEmpty {
                        Button("上次 Git · " + model.git.notice) { model.manage(.git) }.lineLimit(2)
                    }
                    Button("传输任务与历史") { model.manage(.devices, objectID: "active") }
                    Button("配置同步与审核") { model.manage(.devices, objectID: "sync") }
                }
            }.buttonStyle(.borderless).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension LauncherModel {
    func openActivity(_ id: DesktopActivity.Kind) {
        switch id {
        case .goal(let key): goals.show(key)
        case .assistant: desktop.showQuestion()
        case .planner: manage(planner.voice.recording ? .journal : .planner)
        case .handoff: manage(.handoff)
        case .batch: manage(.batch)
        case .voice: presentDictation?()
        case .music: presentMusic?()
        case .command: manage(.commands, objectID: commands.lastRunCommandID)
        case .git: manage(.git, objectID: git.activeID)
        case .transfer: manage(.devices, objectID: "active")
        case .sync(let peer): sync.selection = peer; manage(.devices, objectID: "sync")
        }
    }
}

struct ActivityControls: View {
    let model: LauncherModel
    let id: DesktopActivity.Kind

    @ViewBuilder var body: some View {
        switch id {
        case .voice:
            if model.dictation.phase == .recording { Button("停止并转写") { model.dictation.toggle() } }
            Button("取消") { model.dictation.cancel() }
        case .music:
            if model.music.player.audio.playing { Button("暂停播放") { model.music.player.toggle() } }
        case .command:
            Button("取消命令") { model.commands.cancelRun() }.disabled(model.commands.cancellationRequested)
        case .git:
            Button("取消操作") { model.git.cancel() }.disabled(model.git.cancelling)
        case .transfer(let key):
            if let record = model.devices.jobs[key] {
                TransferControls(record: record, devices: model.devices)
            }
        case .goal(let key): GoalActions(hub: model.goals, id: key)
        case .assistant:
            Button("停止") {
                if model.assistant.voice.active { model.assistant.voice.cancel() } else { model.assistant.cancel() }
            }
        case .planner: Button("悬浮查看") { model.desktop.show(.planner) }
        case .handoff: Button("停止工作流") { model.handoff.cancel() }
        case .batch: Button("停止批处理") { model.batch.cancel() }
        case .sync(let peer):
            if model.sync.canCancel(peer) { Button("取消同步") { model.sync.cancel(peer) } }
        }
    }
}

struct ActivityCard: View {
    let size: CardSize
    @ObservedObject var activities: ActivityCenter
    let model: LauncherModel
    var body: some View {
        if size.showsDetails {
            ActivityList(model: model, activities: activities, compact: true)
        } else {
            let items = activities.items
            Text(items.first.map { "\($0.title) · \($0.status)" } ?? "暂无进行中的任务")
                .lineLimit(1).font(.callout)
            Button("查看全部 · \(items.count)") { model.desktop.show(.tasks) }.controlSize(.small)
        }
    }
}
