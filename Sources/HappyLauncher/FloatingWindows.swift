import AppKit
import SwiftUI
import Combine

enum FloatingID: Hashable {
    case assistant, planner, nudge, goalAlert, handoff, scrollShot, picture(UUID), note(String), tasks, transfers, music, dictation, translation, companion, palette

    var key: String {
        switch self {
        case .assistant: "assistant"
        case .planner: "dayPlanner"
        case .goalAlert: "goalAlert"
        case .nudge: "dayNudge"
        case .handoff: "handoff"
        case .scrollShot: "scrollShot"
        case .picture(let id): "picture-" + id.uuidString
        case .note(let id): "note-" + id
        case .tasks: "activities"
        case .transfers: "transfers"
        case .music: "music"
        case .dictation: "dictation"
        case .translation: "translation"
        case .companion: "companion"
        case .palette: "palette"
        }
    }

    var title: String {
        switch self {
        case .assistant: "小乐助手"
        case .planner: "日程与专注"
        case .goalAlert: "小乐 · 持续任务"
        case .nudge: "小乐提醒"
        case .handoff: "接力盘"
        case .scrollShot: "滚动截图"
        case .picture: "桌面贴图"
        case .note: "悬浮便签"
        case .tasks: "任务中心"
        case .transfers: "文件传输"
        case .music: "音乐播放器"
        case .dictation: "语音转文字"
        case .translation: "快速翻译"
        case .companion: "小乐"
        case .palette: "小乐快捷操作"
        }
    }

    var minimum: NSSize? {
        switch self {
        case .assistant: NSSize(width:465,height:410)
        case .translation: NSSize(width: 368, height: 335)
        case .planner: NSSize(width:340,height:295)
        case .handoff: NSSize(width:360,height:280)
        case .picture: NSSize(width: 258, height: 140)
        case .note: NSSize(width: 320, height: 210)
        case .tasks, .transfers: NSSize(width: 354, height: 220)
        default: nil
        }
    }

    var canHide: Bool { self != .dictation && self != .palette && self != .scrollShot }
}

enum DesktopGeometry {
    static func fit(_ frame: NSRect, to bounds: NSRect) -> NSRect {
        let w = min(frame.width, bounds.width), h = min(frame.height, bounds.height)
        return NSRect(x: min(max(frame.minX, bounds.minX), bounds.maxX - w),
                      y: min(max(frame.minY, bounds.minY), bounds.maxY - h), width: w, height: h)
    }

    static func dock(_ frame: NSRect, in bounds: NSRect) -> NSRect {
        var result = frame
        result.origin.x = frame.midX < bounds.midX ? bounds.minX + 6 : bounds.maxX - frame.width - 6
        return fit(result, to: bounds)
    }

    static func palette(beside ball: NSRect, size: NSSize, in bounds: NSRect) -> NSRect {
        let left = ball.midX > bounds.midX
        let x = left ? ball.minX - size.width - 6 : ball.maxX + 6
        return fit(NSRect(origin: NSPoint(x: x, y: ball.midY - size.height / 2), size: size), to: bounds)
    }
}

final class FloatingPanel: NSPanel {
    let kind: FloatingID
    init(_ kind: FloatingID) {
        self.kind = kind
        var mask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        if kind == .dictation { mask = [.titled, .closable, .nonactivatingPanel] }
        if kind.minimum != nil { mask.insert(.resizable) }
        super.init(contentRect: .zero, styleMask: mask, backing: .buffered, defer: false)
        title = kind.title
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        if kind != .dictation {
            isOpaque = false
            backgroundColor = .clear
        }
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if let minimum = kind.minimum { minSize = minimum }
        if kind == .companion || kind == .palette { level = .statusBar }
    }

    override var canBecomeKey: Bool {
        switch kind {
        case .assistant, .planner, .handoff, .note, .tasks, .transfers, .dictation, .translation: true
        default: false
        }
    }
    override var canBecomeMain: Bool { false }
}

final class FloatingHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// One panel per object. Panels own views, never their underlying work or audio session.
@MainActor
final class FloatingWindows: NSObject, NSWindowDelegate, ObservableObject {
    unowned let model: LauncherModel
    private let defaults: UserDefaults
    private(set) var panels: [FloatingID: FloatingPanel] = [:]
    @Published private(set) var hidden = Set<FloatingID>()
    @Published private(set) var companionEnabled: Bool
    @Published private(set) var horizontal: Bool
    @Published private(set) var recentNote: String?
    var menuChanged: (() -> Void)?
    private var notesObserver: AnyCancellable?
    private var outside: Any?
    private var inside: Any?
    private var pendingPalette: Task<Void, Never>?
    private var arranging = false
    private var noteOrder: [String] = []

    init(model: LauncherModel, defaults: UserDefaults = VaultPreferences.current) {
        self.model = model
        self.defaults = defaults
        companionEnabled = defaults.object(forKey: "desktop.companion") as? Bool ?? true
        horizontal = defaults.bool(forKey: "desktop.horizontal")
        super.init()
        notesObserver = model.store.$data.map { Set($0.notes.map(\.id)) }.removeDuplicates()
            .receive(on: DispatchQueue.main).sink { [weak self] ids in
                guard let self else { return }
                for key in Array(panels.keys) {
                    if case .note(let id) = key, !ids.contains(id),
                       !self.model.store.data.notes.contains(where: { $0.id == id }) { close(key) }
                }
                if let recentNote, !self.model.store.data.notes.contains(where: { $0.id == recentNote }) {
                    self.recentNote = noteOrder.last
                }
            }
    }

    var pointerScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func panel<V: View>(_ id: FloatingID, content: () -> V) -> FloatingPanel {
        if let old = panels[id] { return old }
        let window = FloatingPanel(id)
        let host = FloatingHost(rootView: content().launcherTheme())
        host.sizingOptions = []
        window.contentView = host
        window.delegate = self
        panels[id] = window
        return window
    }

    private func remember(_ window: FloatingPanel) {
        if case .picture = window.kind { return }
        guard !arranging, window.isVisible, window.kind != .palette, window.frame.width > 0 else { return }
        defaults.set(NSStringFromRect(window.frame), forKey: "desktop.frame." + window.kind.key)
    }
    func windowDidMove(_ notification: Notification) {
        if let window = notification.object as? FloatingPanel { remember(window) }
    }
    func windowDidResize(_ notification: Notification) { windowDidMove(notification) }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let panel = sender as? FloatingPanel else { return true }
        if panel.kind == .dictation { model.dictation.cancel() }
        close(panel.kind)
        return false
    }

    func place(_ window: FloatingPanel, size: NSSize) {
        let id = window.kind
        let saved = defaults.string(forKey: "desktop.frame." + id.key).map(NSRectFromString)
        let last = saved.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        let screen = last.flatMap { r in NSScreen.screens.first { $0.frame.contains(NSPoint(x: r.midX, y: r.midY)) } }
        guard let bounds = (screen ?? pointerScreen)?.visibleFrame else { return }
        var frame = NSRect(x: bounds.maxX - size.width - 100, y: bounds.maxY - size.height - 86,
                           width: size.width, height: size.height)
        if id == .dictation {
            frame.origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.minY + 64)
        } else if id == .companion {
            frame.origin.y = bounds.midY - size.height / 2
        } else if id == .music {
            frame.origin = NSPoint(x: bounds.maxX - size.width - 24, y: bounds.maxY - size.height - 24)
            if let old = defaults.string(forKey: "music.topLeft").map(NSPointFromString) {
                frame.origin = NSPoint(x: old.x, y: old.y - size.height)
            }
        } else {
            let offset = CGFloat(panels.values.filter { $0.kind.minimum != nil && $0.isVisible }.count % 7) * 32
            frame.origin.x -= offset
            frame.origin.y -= offset
        }
        if let last {
            if let minSize = id.minimum {
                frame.size = NSSize(width: max(minSize.width, last.width), height: max(minSize.height, last.height))
            }
            frame.origin = NSPoint(x: last.minX, y: last.maxY - frame.height)
        }
        window.setFrame(id == .companion ? DesktopGeometry.dock(frame, in: bounds) : DesktopGeometry.fit(frame, to: bounds), display: true)
    }

    func screensChanged() {
        collapse()
        arranging = true
        defer { arranging = false }
        for (id, panel) in panels {
            guard let bounds = (panel.screen ?? pointerScreen)?.visibleFrame else { continue }
            let frame = id == .companion ? DesktopGeometry.dock(panel.frame, in: bounds)
                                         : DesktopGeometry.fit(panel.frame, to: bounds)
            panel.setFrame(frame, display: true)
        }
    }

    func present(_ window: FloatingPanel) {
        hidden.remove(window.kind)
        window.orderFrontRegardless()
        remember(window)
        menuChanged?()
    }

    func close(_ id: FloatingID) {
        guard let panel = panels.removeValue(forKey: id) else { return }
        if id == .translation && model.translation.request?.surface == .panel { model.translation.cancel() }
        if id == .assistant && model.assistant.voice.active { model.assistant.voice.cancel() }
        remember(panel)
        panel.orderOut(nil)
        panel.delegate = nil
        panel.contentView = nil
        hidden.remove(id)
        if case .note(let key) = id {
            noteOrder.removeAll { $0 == key }
            if !model.store.isReadOnly { _ = model.store.flush() }
        }
        menuChanged?()
    }

    func showQuestion() {
        model.assistant.area = .ask
        show(.assistant)
    }

    func show(_ id: FloatingID) {
        collapse()
        model.leaveStartForDesktop?()
        switch id {
        case .assistant:
            let window = panel(.assistant) { LePanel(center:model.assistant) }
            if !window.isVisible { place(window,size:NSSize(width:540,height:535)) }
            window.ignoresMouseEvents = false
            present(window); window.makeKeyAndOrderFront(nil)
            model.assistant.focus = UUID()
        case .goalAlert: goalPrompt()
        case .nudge: nudge()
        case .picture, .scrollShot: if let window = panels[id] { present(window) }
        case .dictation: model.presentDictation?()
        case .music: model.music.showFloating()
        case .companion: setCompanion(true)
        case .palette: togglePalette()
        default:
            if case .note(let key) = id {
                guard model.store.data.notes.contains(where: { $0.id == key }) else { return }
                recentNote = key
                noteOrder.removeAll { $0 == key }
                noteOrder.append(key)
            }
            let window = panel(id) { FloatingSurface(id: id, desktop: self, store: model.store) }
            if !window.isVisible {
                let size = switch id {
                case .translation: NSSize(width: 420, height: 400)
                case .handoff: NSSize(width: 410, height: 410)
                default: NSSize(width: 390, height: 320)
                }
                place(window, size: size)
            }
            window.ignoresMouseEvents = false
            present(window)
        }
    }

    func goalPrompt() {
        let window = panel(.goalAlert) { GoalAlert(hub:model.goals) }
        let size = NSSize(width:365,height:150)
        if let ball = panels[.companion],ball.isVisible,let bounds = ball.screen?.visibleFrame {
            window.setFrame(DesktopGeometry.palette(beside:ball.frame,size:size,in:bounds),display:true)
        } else if let r = NSScreen.main?.visibleFrame {
            window.setFrame(DesktopGeometry.fit(NSRect(x:r.maxX-size.width-20,y:r.maxY-size.height-20,width:size.width,height:size.height),to:r),display:true)
        }
        present(window)
    }
    func nudge() {
        let window = panel(.nudge) { DayNudge(planner:model.planner) }
        let size = CGSize(width:350,height:142)
        let ball = panels[.companion]
        if let ball,ball.isVisible,let bounds = ball.screen?.visibleFrame {
            window.setFrame(DesktopGeometry.palette(beside:ball.frame,size:size,in:bounds),display:true)
        } else { place(window,size:size) }
        present(window)
    }

    func newNote() {
        guard !model.store.isReadOnly else { return }
        show(.note(model.store.createNote()))
    }

    func unlock() {
        for (key, panel) in panels where panel.ignoresMouseEvents {
            if key == .music { model.music.lock(false) } else { panel.ignoresMouseEvents = false }
        }
        objectWillChange.send()
        menuChanged?()
    }

    func toggleHidden() {
        collapse()
        if hidden.isEmpty {
            hidden = Set(panels.compactMap { $0.key.canHide && $0.value.isVisible ? $0.key : nil })
            if model.assistant.voice.active { hidden.remove(.assistant) }
            for id in hidden { panels[id]?.orderOut(nil) }
        } else {
            for id in hidden { panels[id]?.orderFrontRegardless() }
            hidden.removeAll()
        }
        menuChanged?()
    }

    func setCompanion(_ enabled: Bool) {
        companionEnabled = enabled
        defaults.set(enabled, forKey: "desktop.companion")
        collapse()
        guard enabled else { close(.companion); return }
        let ball = panel(.companion) { CompanionBall(desktop: self, activities: model.activities) }
        place(ball, size: NSSize(width: 76, height: 76))
        present(ball)
    }

    func dockBall() {
        guard let ball = panels[.companion], let screen = ball.screen ?? pointerScreen else { return }
        ball.setFrame(DesktopGeometry.dock(ball.frame, in: screen.visibleFrame), display: true)
        remember(ball)
    }

    func changeShape() {
        horizontal.toggle()
        defaults.set(horizontal, forKey: "desktop.horizontal")
        positionPalette()
    }

    private func positionPalette() {
        guard let palette = panels[.palette], let ball = panels[.companion],
              let bounds = (ball.screen ?? pointerScreen)?.visibleFrame else { return }
        let size = horizontal ? NSSize(width: 430, height: 220) : NSSize(width: 440, height: 326)
        palette.setFrame(DesktopGeometry.palette(beside: ball.frame, size: size, in: bounds), display: true)
    }

    var companionNote: NoteDocument? {
        model.store.data.notes.first { $0.id == recentNote } ?? model.store.data.notes.first
    }

    func openCompanionTool(_ tool: CompanionTool) {
        switch tool {
        case .music: show(.music)
        case .notes:
            if let note = companionNote { show(.note(note.id)) }
            else if model.store.isReadOnly { NSSound.beep() }
            else { newNote() }
        case .translation:
            model.translation.readClipboard(translate: true)
            show(.translation)
            if let ball = panels[.companion], let window = panels[.translation],
               let bounds = ball.screen?.visibleFrame {
                window.setFrame(DesktopGeometry.palette(beside: ball.frame, size: window.frame.size, in: bounds), display: true)
            }
        case .voice: show(.dictation)
        case .transfer: show(.transfers)
        case .tasks: show(.tasks)
        case .planner: show(.planner)
        }
    }

    private func revealPalette(_ navigation: CompanionNavigation) {
        pendingPalette?.cancel()
        pendingPalette = nil
        let palette = panel(.palette) {
            CompanionPalette(desktop: self, activities: model.activities, store: model.store, navigation: navigation)
        }
        positionPalette()
        present(palette)
    }

    func togglePalette(waitForDoubleClick: Bool = false) {
        if pendingPalette != nil || panels[.palette] != nil { collapse(); return }
        if panels[.companion]?.isVisible != true { setCompanion(true) }
        let navigation = CompanionNavigation(.tool(for: model.activities.items.first?.id))
        if waitForDoubleClick {
            // A second mouse-down cancels this even if the user holds the button.
            pendingPalette = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) }
                catch { return }
                self?.revealPalette(navigation)
            }
        } else {
            revealPalette(navigation)
        }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outside = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.collapse() }
        inside = NSEvent.addLocalMonitorForEvents(matching: clicks.union([.keyDown, .scrollWheel])) { [weak self] event in
            guard let self else { return event }
            let overCompanion = event.window != nil &&
                (event.window === panels[.palette] || event.window === panels[.companion])
            if event.type == .rightMouseDown && overCompanion {
                openCompanionTool(navigation.selected)
                return nil
            }
            if event.type == .scrollWheel {
                guard overCompanion,
                      abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                else { return event }
                guard event.momentumPhase.isEmpty, !event.phase.contains(.cancelled) else { return nil }
                if pendingPalette != nil { revealPalette(navigation) }
                let precise = event.hasPreciseScrollingDeltas
                // Keep physical wheel-down mapped to next, even under natural scrolling.
                let delta = !precise && event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
                navigation.scroll(deltaY: delta, precise: precise, timestamp: event.timestamp, began: event.phase.contains(.began))
                return nil
            }
            if event.type == .keyDown {
                if event.keyCode == 53, (event.window?.firstResponder as? NSTextView)?.hasMarkedText() != true { collapse(); return nil }
            } else if event.window !== panels[.palette] && event.window !== panels[.companion] && (event.window is FloatingPanel || !(event.window is NSPanel)) {
                collapse()
            }
            return event
        }
    }

    func collapse() {
        pendingPalette?.cancel()
        pendingPalette = nil
        if let outside { NSEvent.removeMonitor(outside); self.outside = nil }
        if let inside { NSEvent.removeMonitor(inside); self.inside = nil }
        close(.palette)
    }
}
