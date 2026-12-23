import AppKit
import SwiftUI

enum CompanionTool: String, CaseIterable, Identifiable {
    case music = "听歌", notes = "便签", voice = "语音", translation = "翻译", transfer = "传输", tasks = "任务", planner = "日程"
    var id: Self { self }
    func adjacent(forward: Bool) -> Self {
        let tools = Self.allCases
        let index = tools.firstIndex(of: self)!
        return tools[(index + (forward ? 1 : tools.count - 1)) % tools.count]
    }

    var symbol: String {
        switch self {
        case .music: "music.note"
        case .notes: "note.text"
        case .voice: "mic.fill"
        case .translation: "character.bubble"
        case .transfer: "paperplane.fill"
        case .planner: "timer"
        case .tasks: "list.bullet.rectangle"
        }
    }
    static func tool(for activity: DesktopActivity.Kind?) -> Self {
        switch activity {
        case .planner: .planner
        case .voice: .voice
        case .transfer: .transfer
        case .music: .music
        case nil: .notes
        default: .tasks
        }
    }
}

/// One selection per open palette, shared by clicks and scrolling over either window.
@MainActor @Observable
final class CompanionNavigation {
    private(set) var selected: CompanionTool
    private var distance: CGFloat = 0
    private var lastEvent: TimeInterval = 0
    private var lastStep: TimeInterval = -.infinity

    init(_ initial: CompanionTool) {
        selected = initial
    }

    func select(_ tool: CompanionTool) {
        distance = 0
        lastStep = -.infinity
        selected = tool
    }

    func scroll(deltaY: CGFloat, precise: Bool, timestamp: TimeInterval, began: Bool = false) {
        guard deltaY != 0 else { return }
        if precise {
            // Accumulate small trackpad deltas, without skipping several tools on a flick.
            if began || timestamp - lastEvent > 0.25 || distance * deltaY < 0 { distance = 0 }
            lastEvent = timestamp
            if !began && timestamp - lastStep < 0.10 { return }
            distance += deltaY
            guard abs(distance) >= 36 else { return }
        }
        select(selected.adjacent(forward: deltaY < 0))
        if precise { lastStep = timestamp }
    }
}

struct CompanionFace: View {
    let headphones: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var blinking = false
    var body: some View {
        Canvas { context, size in
            let unit = min(size.width, size.height) / 60
            context.scaleBy(x: unit, y: unit)
            func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ color: Color) {
                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: w, height: h)), with: .color(color))
            }
            let ink = Color(red: 0.20, green: 0.12, blue: 0.09)
            let navy = Color(red: 0.12, green: 0.18, blue: 0.29)
            context.fill(Path(ellipseIn: CGRect(x: 4, y: 5, width: 52, height: 52)),
                         with: .radialGradient(Gradient(colors: [.white, Color(red: 1, green: 0.95, blue: 0.47),
                                                                  Color(red: 1, green: 0.78, blue: 0.22), .orange]),
                                               center: CGPoint(x: 19, y: 11), startRadius: 0, endRadius: 45))
            for x in [17.0, 38.0] { oval(x, blinking ? 32 : 28, 4.6, blinking ? 1.8 : 9, ink) }
            oval(11, 37, 8, 4.5, .red.opacity(0.36))
            oval(41, 37, 8, 4.5, .red.opacity(0.36))
            var smile = Path()
            smile.move(to: CGPoint(x: 26, y: 37))
            smile.addQuadCurve(to: CGPoint(x: 34, y: 37), control: CGPoint(x: 30, y: 43))
            context.stroke(smile, with: .color(ink), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            if headphones {
                var band = Path()
                band.addArc(center: CGPoint(x: 30, y: 30), radius: 26, startAngle: .degrees(180),
                            endAngle: .degrees(360), clockwise: false)
                context.stroke(band, with: .color(navy), lineWidth: 4)
                for x in [0.0, 50.0] {
                    context.fill(Path(roundedRect: CGRect(x: x, y: 26, width: 10, height: 17), cornerRadius: 5),
                                 with: .color(navy))
                }
            }
        }
        .task(id: reduceMotion) {
            blinking = false
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(Double.random(in: 5...10)))
                    blinking = true
                    try await Task.sleep(for: .milliseconds(135))
                    blinking = false
                } catch { return }
            }
        }
    }
}

/// Use AppKit screen coordinates so dragging never changes the gesture's own reference point.
private struct BallHandle: NSViewRepresentable {
    let desktop: FloatingWindows
    final class Handle: NSView {
        weak var desktop: FloatingWindows?
        var origin = NSPoint.zero
        var start = NSPoint.zero
        var moved = false
        var clickCount = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            origin = window?.frame.origin ?? .zero
            start = NSEvent.mouseLocation
            moved = false
            clickCount = event.clickCount
            if clickCount == 2 { desktop?.collapse() }
        }
        override func mouseDragged(with event: NSEvent) {
            let now = NSEvent.mouseLocation
            let dx = now.x - start.x, dy = now.y - start.y
            guard moved || hypot(dx, dy) > 4 else { return }
            if !moved { desktop?.collapse(); moved = true }
            window?.setFrameOrigin(NSPoint(x: origin.x + dx, y: origin.y + dy))
        }
        override func mouseUp(with event: NSEvent) {
            if moved { desktop?.dockBall() }
            else if clickCount == 2 { desktop?.model.presentStart?() }
            else if clickCount == 1 { desktop?.togglePalette(waitForDoubleClick: true) }
        }
        override func accessibilityPerformPress() -> Bool { desktop?.togglePalette(); return true }
    }
    func makeNSView(context: Context) -> Handle {
        let view = Handle()
        view.desktop = desktop
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel("桌面小乐，展开快捷操作")
        view.setAccessibilityHelp("双击打开开始屏幕。菜单展开后，滚轮选择，右键打开所选悬浮窗。")
        return view
    }
    func updateNSView(_ nsView: Handle, context: Context) {}
}

struct CompanionBall: View {
    let desktop: FloatingWindows
    @ObservedObject var activities: ActivityCenter
    @State private var hover = false

    var body: some View {
        let items = activities.items
        let first = items.first
        let active = CompanionTool.tool(for: first?.id)
        let color: Color = active == .voice ? .red : Color.launcherAccent
        ZStack {
            Circle().fill(Color.launcherPanel)
            Circle().strokeBorder(Color.launcherLine, lineWidth: 3)
            if let first {
                Circle().trim(from: 0, to: first.progress ?? 1)
                    .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90)).padding(1.5)
            }
            CompanionFace(headphones: active == .music).padding(5)
            if first != nil {
                Image(systemName: active == .planner || first?.id == .assistant ? first?.icon ?? active.symbol : active.symbol).font(.system(size: 11, weight: .bold))
                    .foregroundStyle(active == .voice ? Color.white : Color.onLauncherAccent)
                    .frame(width: 23, height: 23).background(color, in: Circle())
                    .offset(x: 23, y: 22)
            }
            if first == nil { LeBallHint(memory:desktop.model.memory,activity:activities) }
            if items.count > 1 {
                Text("\(items.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 19, height: 19).background(.white, in: Circle()).offset(x: 24, y: -23)
            }
        }
        .padding(5).opacity(items.isEmpty && !hover ? 0.83 : 1)
        .overlay(BallHandle(desktop: desktop))
        .handoffDrop(desktop.model.handoff,reveal:true)
        .onHover { hover = $0 }
        .help((first.map { $0.title + " · " + $0.status } ?? "小乐 · 拖入素材可接力")
              + "\n左键展开菜单，双击打开开始屏幕\n滚轮选择，右键打开悬浮窗")
    }
}

struct CompanionPalette: View {
    @ObservedObject var desktop: FloatingWindows
    @ObservedObject var activities: ActivityCenter
    @ObservedObject var store: WorkspaceStore
    let navigation: CompanionNavigation
    private var model: LauncherModel { desktop.model }
    private var left: Bool {
        guard let ball = desktop.panels[.companion], let screen = ball.screen else { return false }
        return ball.frame.midX < screen.visibleFrame.midX
    }
    private var selected: CompanionTool {
        navigation.selected
    }

    var body: some View {
        Group {
            if desktop.horizontal {
                VStack(spacing: 9) {
                    HStack(spacing: 8) { options }
                    controls
                }.padding(14).background(surface)
            } else {
                HStack(spacing: 10) {
                    if left { fan }
                    controls.padding(13).background(surface)
                    if !left { fan }
                }
            }
        }
        .padding(desktop.horizontal ? 0 : 6).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.dictation.active) { _, active in if active { navigation.select(.voice) } }
    }

    private var surface: some View {
        Color.clear.launcherPanel(radius: 20)
    }

    private var fan: some View {
        ZStack { options }.frame(width: 138, height: 310)
    }
    private var options: some View {
        ForEach(Array(CompanionTool.allCases.enumerated()), id: \.element) { index, item in
            let on = selected == item
            let angle = (Double(index) - Double(CompanionTool.allCases.count - 1) / 2) * 0.40
            Button {
                if item == .translation { desktop.openCompanionTool(item) }
                else { navigation.select(item) }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: item.symbol).font(.system(size: 15, weight: .medium))
                    Text(item.rawValue).font(.system(size: 10.5))
                }
                .frame(width: 48, height: 48)
                .foregroundStyle(on ? Color.onLauncherAccent : Color.primary)
                .background(on ? Color.launcherAccent : Color.launcherPanel, in: Circle())
                .overlay(Circle().strokeBorder(Color.launcherLine))
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(item == .translation ? "翻译当前剪贴板文字" : "\(item.rawValue) · 滚轮切换，右键打开当前选中的悬浮窗")
            .accessibilityAddTraits(on ? .isSelected : [])
            .offset(x: desktop.horizontal ? 0 : (left ? 1 : -1) * (132 * cos(angle) - 90),
                    y: desktop.horizontal ? 0 : 137 * sin(angle))
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(selected.rawValue, systemImage: selected.symbol).font(.headline)
                Button { desktop.showQuestion() } label: {
                    Label("问小乐",systemImage:"sparkles").font(.callout.bold()).foregroundStyle(Color.launcherAccent)
                }.help("文字和语音指令")
                Spacer()
                Button { desktop.collapse() } label: { Image(systemName: "xmark.circle.fill") }.help("收起")
            }.buttonStyle(.plain)
            Group {
                switch selected {
                case .planner:
                    let planner = model.planner
                    Text(activities.items.first(where: { $0.id == .planner })?.status ?? "今天还有 \(planner.today(Date()).filter { !$0.done }.count) 项").font(.callout).lineLimit(1)
                    HStack {
                        if planner.voice.recording { Button("停止保存") { planner.voice.stop(save:true) } }
                        else if let item = planner.due.first {
                            Button("继续") { planner.resume(item) }
                            Button("稍后") { planner.respond(item.id,minutes:10) }
                        } else if let block = planner.book.focus {
                            Button(block.end == nil ? "继续" : "暂停") { planner.pause() }
                        } else { Button("专注") { planner.beginFocus(minutes:planner.focusMinutes) } }
                        Button("待办") { model.manage(.planner); planner.create() }
                        Button("浮窗") { desktop.show(.planner) }
                    }
                case .notes:
                    let latest = desktop.companionNote
                    Text(latest?.title ?? "随手写点什么").lineLimit(1)
                    HStack {
                        Button("新建便签") { desktop.newNote() }.disabled(store.isReadOnly)
                        if let latest {
                            Button("续写") { desktop.show(.note(latest.id)) }
                            Menu("更多") {
                                ForEach(store.data.notes) { note in
                                    Button(note.title) { desktop.show(.note(note.id)) }
                                }
                            }.fixedSize()
                        }
                    }
                case .translation:
                    Text("中文译成英文，外文译成中文").font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("翻译剪贴板") { desktop.openCompanionTool(.translation) }
                        Button("手动输入") { desktop.show(.translation) }
                    }
                case .voice:
                    Text(model.dictation.active ? model.dictation.summary : (Privacy.useLocal ? "本机普通话识别" : "停止后确认上传"))
                        .foregroundStyle(model.dictation.active ? .orange : .secondary).font(.callout)
                    HStack {
                        if model.dictation.phase == .recording {
                            Button("停止并转写") { model.dictation.toggle() }
                        } else if !model.dictation.active {
                            Button("开始录音") {
                                desktop.show(.dictation)
                                model.dictation.toggle()
                            }
                            Button("浮窗") { desktop.show(.dictation) }
                        }
                        if model.dictation.active {
                            Button("取消") { model.dictation.cancel() }
                            Button("浮窗") { desktop.show(.dictation) }
                        }
                    }
                case .music:
                    Text(model.music.player.title).lineLimit(1)
                    HStack {
                        MusicControls(player: model.music.player)
                        Button("浮窗") { desktop.show(.music) }
                    }
                case .transfer:
                    TransferShortcuts(desktop: desktop, devices: model.devices)
                case .tasks:
                    Text(activities.items.first?.status ?? "暂无进行中的任务").lineLimit(1)
                    Button("查看任务 · \(activities.items.count)") { desktop.show(.tasks) }
                }
            }.controlSize(.small)
            Divider()
            HStack {
                Button(desktop.horizontal ? "扇形" : "横条", systemImage: desktop.horizontal ? "circle.grid.2x2" : "rectangle") {
                    desktop.changeShape()
                }
                Spacer()
                Button { desktop.show(.handoff) } label: { Image(systemName:"tray.full") }
                    .help("接力盘").accessibilityLabel("接力盘")
                Button { model.studio.capture() } label: { Image(systemName: "viewfinder") }
                    .help("区域截图并贴图").accessibilityLabel("区域截图并贴图")
                Button { model.presentSearch?() } label: { Image(systemName: "magnifyingglass") }
                    .help("万能搜索").accessibilityLabel("万能搜索")
                Button("开始") { model.presentStart?() }
                Button("管理") {
                    let page: ManagementSection = switch selected {
                    case .music: .music
                    case .notes: .notes
                    case .voice: .dictation
                    case .translation: .translation
                    case .planner: .planner
                    case .tasks: .activities
                    case .transfer: .devices
                    }
                    model.manage(page, objectID: selected == .transfer ? "active" : selected == .notes ? desktop.recentNote : nil)
                }
            }.font(.callout).buttonStyle(.plain).foregroundStyle(Color.launcherAccent)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TransferShortcuts: View {
    let desktop: FloatingWindows
    @ObservedObject var devices: DeviceController
    var body: some View {
        if let job = devices.currentTransfer() {
            Text("\(devices.transferPhase(job)) · \(Int(job.progress * 100))%").lineLimit(1)
            HStack {
                if job.canResume && job.outgoing && !devices.isRenewing(job) {
                    Button("继续") { devices.retry(job) }
                } else if job.state == .transferring && job.supportsResume == true || devices.isRenewing(job) {
                    Button("暂停") { devices.pauseTransfer(job.id) }
                }
                Button("查看传输") { desktop.show(.transfers) }
            }
        } else {
            Text("暂无传输任务")
            Button("设备与传输") { desktop.model.manage(.devices, objectID: "active") }
        }
    }
}
