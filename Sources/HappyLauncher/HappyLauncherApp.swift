import AppKit
import Carbon.HIToolbox
import SwiftUI

enum AppVersion {
    static let current = displayString(info: Bundle.main.infoDictionary ?? [:])

    static func displayString(info: [String: Any]) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        if version.isEmpty { return build.isEmpty ? "开发版" : "Build \(build)" }
        return build.isEmpty ? "v\(version)" : "v\(version) (\(build))"
    }
}

@main
struct HappyLauncherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("打开开始屏幕") { appDelegate.showStart() }
                    Button("管理中心") { appDelegate.showManagement() }.keyboardShortcut(",")
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var instance: SingleInstance?
    private var didLaunch = false
    private(set) lazy var model = LauncherModel()
    private var statusItem: NSStatusItem?
    private var managementWindow: NSWindow?
    private var startWindow: NSWindow?
    private var quickSearch: StartWindow?
    private var music: MusicWindows { model.music }
    private var desktop: FloatingWindows { model.desktop }
    private var dictationPanel: FloatingPanel? { desktop.panels[.dictation] }
    private var activationObserver: NSObjectProtocol?
    private var previousApp: NSRunningApplication?

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if !TRANSFER_PROBE
        let restore = BackupPanel.requestedOnLaunch()
        instance = SingleInstance.start()
        if restore { BackupPanel.restore() }
        while true {
            do {
                let db = try EncryptedVault.open(AppPaths.dataDirectory, localUnlock: .current)
                let migrateDefaults = ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_DATA_DIR"] == nil
                try VaultPreferences.current.connect(db, legacy: migrateDefaults ? .standard : nil)
                break
            } catch {
                let alert = NSAlert()
                alert.messageText = "无法打开加密数据库"
                alert.informativeText = error.localizedDescription + " 请检查钥匙串和磁盘空间后重试。"
                alert.addButton(withTitle: "退出")
                alert.addButton(withTitle: "从密码备份恢复…")
                guard alert.runModal() == .alertSecondButtonReturn, BackupPanel.restore() else { exit(1) }
            }
        }
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        didLaunch = true
        NSApp.setActivationPolicy(.accessory)
        #if TRANSFER_PROBE
        Task { await TransferProbe.run(model.store) }
        #else
        NotificationCenter.default.addObserver(self, selector: #selector(preferenceError), name: VaultPreferences.failed, object: nil)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        model.leaveStartForDesktop = { [weak self] in self?.hideStart(restoreFocus: true) }
        model.presentManagement = { [weak self] in self?.showManagement() }
        model.presentSearch = { [weak self] in self?.toggleSearch() }
        model.closeSearch = { [weak self] restore in
            guard let self else { return }
            if model.startVisible { hideStart(restoreFocus: restore) }
            else { hideQuickSearch(restore: restore) }
        }
        model.hotKey.onAssistant = { [weak self] in self?.askLe() }
        model.hotKey.onHandoff = { [weak self] in
            guard let self else { return }
            if desktop.panels[.handoff]?.isVisible == true { desktop.close(.handoff) }
            else { desktop.show(.handoff) }
        }
        model.hotKey.onShot = { [weak self] in self?.model.studio.capture() }
        model.prepareScreenshot = { [weak self] in
            guard let self else { return {} }
            let visible = self.desktop.panels.values.filter { $0.isVisible && $0.kind != .dictation }
            let manager = self.managementWindow?.isVisible == true ? self.managementWindow : nil
            manager?.orderOut(nil)
            visible.forEach { $0.orderOut(nil) }
            return { [weak self] in
                guard let self else { return }
                manager?.orderFront(nil)
                for window in visible where self.desktop.panels[window.kind] === window && !self.desktop.hidden.contains(window.kind) {
                    window.orderFrontRegardless()
                }
            }
        }
        model.hotKey.onSearch = { [weak self] in self?.toggleSearch() }
        model.finder.preload()
        model.presentStart = { [weak self] in self?.showStart() }
        model.presentDictation = { [weak self] in self?.showDictation() }
        model.presentMusic = { [weak self] in self?.showMusic() }
        model.onDictationPageVisibility = { [weak self] in self?.updateDictationPanel() }
        model.hotKey.onDictate = { [weak self] in
            guard let self else { return }
            if model.dictation.active { model.dictation.toggle(); return }
            if VoiceInput.shared.handleShortcut(in: NSApp.keyWindow) { return }
            if managementWindow?.isKeyWindow != true || model.section != .dictation { showDictation() }
            model.dictation.toggle()
        }
        model.dismissStart = { [weak self] in self?.hideStart(restoreFocus: false) }
        model.hotKey.onActivate = { [weak self] in
            guard let self, !self.model.startVisible else { return }
            self.showStart()
        }
        model.clipboardMonitor.start()
        model.hotKey.start()
        VoiceInput.shared.session.microphoneBusy = { [weak self] in
            guard let self else { return true }
            return model.dictation.active || model.planner.voice.recording || model.planner.voice.requesting || model.assistant.voice.active
        }
        model.dictation.microphoneBusy = { [weak self] in
            guard let self else { return false }
            return VoiceInput.shared.active || model.planner.voice.recording || model.planner.voice.requesting || model.assistant.voice.active
        }
        model.planner.start()
        model.goals.start()
        model.knowledge.startIndexing()
        configureStatusItem()
        if desktop.companionEnabled { desktop.setCompanion(true) }
        model.sync.onAttention = { [weak self] in
            self?.model.devices.page = "配置同步"
            self?.model.manage(.devices)
        }
        model.devices.onAttention = { [weak self] in
            self?.model.section = .devices
            self?.showManagement()
        }
        model.sync.monitorSystemEvents()
        if model.devices.settings.enabled && !Privacy.privateMode {
            Task { do { try await model.devices.start() } catch { model.devices.notice = error.localizedDescription } }
        }
        model.projects.frontAppPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            let pid = app.processIdentifier
            Task { @MainActor in self?.model.projects.frontAppPID = pid }
        }
        let defaultLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        if (defaultLaunch && music.player.current == nil && !VaultPreferences.current.bool(forKey: "hasSeenManagementV2")) || ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_SHOW_MANAGEMENT"] == "1" {
            showManagement()
            VaultPreferences.current.set(true, forKey: "hasSeenManagementV2")
        }
        #endif
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "HappyLauncher")
        item.button?.toolTip = "HappyLauncher · 开始屏幕"
        item.menu = makeStatusMenu(desktop: desktop, music: music)
        statusItem = item
    }

    func makeStatusMenu(desktop: FloatingWindows, music: MusicWindows) -> NSMenu {
        let menu = NSMenu()
        func group(_ title: String) -> NSMenu {
            let child = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
            return child
        }
        @discardableResult func add(_ parent: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
            let entry = parent.addItem(withTitle: title, action: action, keyEquivalent: "")
            entry.target = self
            return entry
        }
        menu.addItem(withTitle: "HappyLauncher \(AppVersion.current)", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        add(menu, "开始屏幕", #selector(showStart))
        add(menu, "万能搜索", #selector(toggleSearch))
        add(menu, "问小乐", #selector(askLe))
        add(menu, "语音转文字", #selector(showDictation))
        add(menu, "任务中心…", #selector(showActivities))
        menu.addItem(.separator())
        let day = group("日常工作")
        add(day, "日程与专注", #selector(showToday))
        add(day, "新建待办与提醒…", #selector(addPlan))
        add(day, "持续任务", #selector(showGoals))
        add(day, "现场与布局…", #selector(showDesk))
        add(day, "语音记录…", #selector(showJournal))
        add(day, "新建悬浮便签", #selector(newFloatingNote))
        let tray = group("接力盘")
        add(tray, "悬浮接力盘", #selector(showHandoff))
        add(tray, "剪贴板加入接力盘", #selector(collectClipboard))
        add(tray, "截图加入接力盘", #selector(collectCapture))
        let shots = group("截图与贴图")
        add(shots, "区域截图并贴图", #selector(captureRegion))
        add(shots, "滚动长截图…", #selector(captureScroll))
        add(shots, "截图并识别文字", #selector(captureOCR))
        add(shots, "粘贴剪贴板图片到桌面", #selector(pastePicture))
        let windows = group("桌面与悬浮窗")
        add(windows, "小乐快捷操作", #selector(showCompanion))
        let ball = add(windows, "隐藏桌面小乐", #selector(toggleCompanion))
        let hide = add(windows, "隐藏悬浮窗和小乐", #selector(toggleHidden))
        add(windows, "解除所有窗口穿透", #selector(unlockWindows))
        desktop.menuChanged = { [weak desktop, weak hide, weak ball] in
            guard let desktop else { return }
            ball?.title = desktop.companionEnabled ? "隐藏桌面小乐" : "显示桌面小乐"
            hide?.title = desktop.hidden.isEmpty ? "隐藏悬浮窗和小乐" : "恢复悬浮窗和小乐"
        }
        desktop.menuChanged?()
        let player = group("音乐播放器")
        add(player, "打开播放器", #selector(showMusic))
        let floating = add(player, "显示音乐悬浮窗", #selector(toggleFloatingMusic))
        music.menuChanged = { [weak music, weak floating] in
            guard let music else { return }
            floating?.title = music.locked ? "解锁音乐悬浮窗" : (music.floating ? "隐藏音乐悬浮窗" : "显示音乐悬浮窗")
        }
        menu.addItem(.separator())
        add(menu, "隐私与安全…", #selector(showPrivacy))
        add(menu, "管理中心", #selector(showManagement))
        menu.addItem(.separator())
        add(menu, "退出 HappyLauncher", #selector(quitApp)).keyEquivalent = "q"
        return menu
    }

    @objc private func preferenceError() {
        model.notice = "偏好仅在本次运行生效。加密数据库写入失败，请检查磁盘空间。"
    }
    @objc private func showPrivacy() { model.manage(.privacy) }

    @objc private func toggleSearch() {
        desktop.collapse()
        if quickSearch?.isVisible == true { hideQuickSearch(restore: true); return }
        guard model.commands.pendingCommand == nil, model.pinRequest == nil, !model.confirmingMerge,
              model.devices.composerDeviceID == nil, NSApp.modalWindow == nil else { return }
        if model.startVisible { hideStart(restoreFocus: false) }
        else {
            let app = NSWorkspace.shared.frontmostApplication
            previousApp = app?.processIdentifier == getpid() ? nil : app
        }
        if quickSearch == nil {
            let window = StartWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            window.title = "HappyLauncher · 万能搜索"
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .floating
            window.hasShadow = true
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let host = NSHostingView(rootView: CompactSearchView(center: model.finder).launcherTheme())
            host.sizingOptions = []
            window.contentView = host
            window.delegate = self
            window.onEscape = { [weak self] in self?.hideQuickSearch(restore: true) }
            window.onSearchKey = { [weak self] event in self?.model.finder.handleKey(event) ?? false }
            quickSearch = window
        }
        guard let window = quickSearch, let bounds = desktop.pointerScreen?.visibleFrame else { return }
        let width = min(770, bounds.width - 24), height = min(542, bounds.height - 24)
        window.setFrame(NSRect(x: bounds.midX - width / 2, y: bounds.minY + (bounds.height - height) * 0.62,
                               width: width, height: height), display: true)
        model.finder.begin()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func hideQuickSearch(restore: Bool) {
        guard quickSearch?.isVisible == true else { return }
        quickSearch?.orderOut(nil)
        model.finder.end()
        if restore { previousApp?.activate(options: []) }
    }

    @objc private func captureScroll() { model.studio.scrolling.begin() }
    @objc private func captureRegion() { model.studio.capture() }
    @objc private func captureOCR() { model.studio.capture(forOCR: true) }
    @objc private func pastePicture() {
        if let data = NSPasteboard.general.data(forType: .png) ?? NSPasteboard.general.data(forType: .tiff),
           let image = try? ToolImage.load(data, name: "剪贴板图片") {
            model.studio.select(image); model.studio.pin(image)
        } else { model.manage(.shots); model.studio.paste() }
    }

    @objc private func showCompanion() { desktop.togglePalette() }
    @objc private func toggleCompanion() { desktop.setCompanion(!desktop.companionEnabled) }
    @objc private func showActivities() { model.manage(.activities) }
    @objc private func newFloatingNote() { desktop.newNote() }
    @objc private func toggleHidden() { desktop.toggleHidden() }
    @objc private func unlockWindows() { desktop.unlock() }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if didLaunch { desktop.screensChanged() }
    }

    @objc func showMusic() {
        desktop.collapse()
        hideStart(restoreFocus: false)
        music.show()
    }

    @objc func toggleFloatingMusic() { music.toggleFloating() }

    func application(_ application: NSApplication, open urls: [URL]) {
        showMusic()
        music.player.open(urls)
    }

    @objc func showDictation() {
        hideStart(restoreFocus: true)
        showDictationPanel()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? NSWindow === managementWindow { updateDictationPanel() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === quickSearch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.quickSearch?.isKeyWindow == false else { return }
                self.hideQuickSearch(restore: false)
            }
        }
        if notification.object as? NSWindow === managementWindow { updateDictationPanel() }
    }

    private func updateDictationPanel() {
        if managementWindow?.isKeyWindow == true && model.section == .dictation {
            // Moving the session back into the page must not trigger windowShouldClose.
            dictationPanel?.orderOut(nil)
        } else if model.dictation.active {
            showDictationPanel()
        }
    }

    private func showDictationPanel() {
        desktop.collapse()
        let panel = desktop.panel(.dictation) {
            DictationView(session: model.dictation, hotKey: model.hotKey,
                          close: { [weak self] in self?.dictationPanel?.performClose(nil) },
                          saveNote: model.store.isReadOnly ? nil : { [weak self] in
                              self?.model.saveDictationNote()
                              self?.desktop.close(.dictation)
                          }).background(LauncherBackdrop())
        }
        if !panel.isVisible {
            let frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 510, height: 302))
            desktop.place(panel, size: frame.size)
        }
        desktop.present(panel)
    }

    @objc func showManagement() {
        hideQuickSearch(restore: false)
        desktop.collapse()
        hideStart(restoreFocus: false)
        if managementWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "HappyLauncher · 管理中心"
            window.titlebarSeparatorStyle = .none
            window.minSize = NSSize(width: 1080, height: 680)
            window.contentView = NSHostingView(rootView: ManagementView(model: model, store: model.store).launcherTheme())
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setFrameAutosaveName("HappyLauncherManagementV2")
            window.center()
            managementWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        managementWindow?.deminiaturize(nil)
        managementWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showStart() {
        desktop.collapse()
        model.refreshFiles()
        guard model.commands.pendingCommand == nil, model.pinRequest == nil, !model.confirmingMerge, model.devices.composerDeviceID == nil else {
            if !model.startVisible { showManagement() }
            return
        }
        if quickSearch?.isVisible == true { hideQuickSearch(restore: false) }
        else if !model.startVisible {
            let app = NSWorkspace.shared.frontmostApplication
            previousApp = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : app
        }
        if startWindow == nil {
            let window = StartWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.title = "HappyLauncher · 开始屏幕"
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: StartScreenView(model: model, store: model.store, commands: model.commands,
                                                                          onClose: { [weak self] in self?.hideStart(restoreFocus: true) }).launcherTheme())
            window.onEscape = { [weak self] in self?.hideStart(restoreFocus: true) }
            window.onSearchKey = { [weak self] event in
                guard let self, !model.search.isEmpty || model.finder.scope != .all else { return false }
                return model.finder.handleKey(event)
            }
            startWindow = window
        }
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        if let screen { startWindow?.setFrame(screen.visibleFrame, display: true) }
        model.finder.begin()
        model.search = ""
        model.startVisible = true
        model.focusToken = UUID()
        NSApp.activate(ignoringOtherApps: true)
        startWindow?.makeKeyAndOrderFront(nil)
    }

    func hideStart(restoreFocus: Bool) {
        guard model.startVisible else { return }
        guard model.commands.pendingCommand == nil, model.pinRequest == nil, !model.confirmingMerge else { return }
        _ = model.store.flush()
        startWindow?.orderOut(nil)
        model.startVisible = false
        model.finder.end()
        if restoreFocus { previousApp?.activate(options: []) }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === managementWindow && model.assistant.voice.active && desktop.panels[.assistant]?.isVisible != true {
            model.assistant.voice.cancel()
        }
        _ = model.store.flush()
        sender.orderOut(nil)
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard didLaunch else { return false }
        if let version = LaunchVersion(bundle: .main) {
            SingleInstance.inform(SingleInstance.duplicateMessage(running: version, attempted: version))
        } else { showStart() }
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard didLaunch else { return .terminateNow }
        if model.backingUp || model.assistant.active || model.planner.voice.transcribing != nil || model.planner.voice.recording || model.planner.voice.requesting || model.desk.busy || model.handoff.busy || model.batch.busy || model.studio.scrolling.active || model.studio.capturing || model.commands.isRunning || model.git.busy || model.devices.hasActiveTransfers || model.devices.hasActiveSync || !model.sync.busy.isEmpty {
            let alert = NSAlert()
            alert.messageText = "仍有任务正在运行"
            alert.informativeText = "请等待任务完成，或在对应功能中停止后退出。关闭窗口不会中断任务。"
            alert.runModal()
            return .terminateCancel
        }
        do { try model.goals.saveOpenDrafts() }
        catch {
            let alert = NSAlert()
            alert.messageText = "无法保存正在修订的任务副本"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return .terminateCancel
        }
        if !model.store.isReadOnly && !model.store.flush() {
            let alert = NSAlert()
            alert.messageText = "内容保存失败"
            alert.informativeText = "草稿仍在内存中，请修复存储问题后重试，或检查可用磁盘空间。"
            alert.runModal()
            return .terminateCancel
        }
        do { try BackupPanel.prepareRestartIfNeeded() }
        catch {
            NSAlert(error: error).runModal()
            return .terminateCancel
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        guard didLaunch else { return }
        desktop.collapse()
        model.translation.cancel()
        model.translation.packages.cancel()
        model.assistant.voice.cancel()
        VoiceInput.shared.cancel()
        model.dictation.cancel()
        model.knowledge.stopIndexing()
        model.clipboardMonitor.stop()
        TemporaryExchange.cleanup()
        model.hotKey.stop()
        model.sync.shutdown()
        model.devices.composerDeviceID = nil
        model.devices.stop(persist: false)
        _ = model.store.flush()
    }

    @objc func copyFilePaths(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        do { try FinderPathService.copy(from: pasteboard, to: .general, shell: userData == "shell") }
        catch let failure { error.pointee = failure.localizedDescription as NSString }
    }

    @objc private func askLe() {
        if desktop.panels[.assistant]?.isVisible == true { desktop.close(.assistant) }
        else { hideQuickSearch(restore:false); desktop.showQuestion() }
    }
    @objc private func showGoals() { hideQuickSearch(restore:false);model.goals.show() }
    @objc private func showToday() { desktop.show(.planner) }
    @objc private func addPlan() { model.manage(.planner); model.planner.create() }
    @objc private func showDesk() { model.manage(.desk) }
    @objc private func showJournal() { model.manage(.journal) }
    @objc private func showHandoff() { desktop.show(.handoff) }
    @objc private func collectClipboard() { model.handoff.paste(reveal:true) }
    @objc private func collectCapture() { model.studio.capture(toHandoff:true) }

    @objc func addToHandoff(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        do {
            let input = try model.handoff.read(pasteboard,source:"系统服务")
            try model.handoff.insert(input)
            desktop.show(.handoff)
        } catch let failure { error.pointee = failure.localizedDescription as NSString }
    }

    @objc func handleSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let input = SelectionInput.read(pasteboard)
        guard !input.isEmpty else { error.pointee = "没有收到文字或文件，请重新选择内容。"; return }
        guard model.commands.pendingCommand == nil, !model.commands.isRunning else {
            error.pointee = "请先完成当前运行或关闭参数窗口，再接收新的选中内容。"
            return
        }
        model.commands.receive(input)
        model.manage(.commands)
    }
}

final class StartWindow: NSWindow {
    var onEscape: (() -> Void)?
    var onSearchKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    private var canDismiss: Bool {
        attachedSheet == nil && (firstResponder as? NSTextView)?.hasMarkedText() != true
    }
    override func sendEvent(_ event: NSEvent) {
        // Field editors otherwise consume the first Escape and leave the overlay open.
        if event.type == .keyDown, canDismiss, onSearchKey?(event) == true { return }
        if event.type == .keyDown, event.keyCode == kVK_Escape, canDismiss {
            onEscape?()
            return
        }
        super.sendEvent(event)
    }
    override func cancelOperation(_ sender: Any?) {
        guard canDismiss else { return }
        onEscape?()
    }
}
