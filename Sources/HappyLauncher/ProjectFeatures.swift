import AppKit
import ApplicationServices
import UniformTypeIdentifiers

struct ProjectEntry: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var kind: String = "project"
    var resource: FileReference?
    var appBundleID = "com.microsoft.VSCode"
    var windowSession: String?
    var windowID: String?
}

// Immutable AX handles cross the worker boundary only after enumeration has finished.
struct LiveWindow: Identifiable, @unchecked Sendable {
    let id: String
    let pid: pid_t
    let appBundleID: String
    let appName: String
    let title: String
    let document: String?
    let element: AXUIElement
}

enum ProjectPaths {
    static func validate(_ url: URL) throws {
        let kind = try FileKind.read(url)
        guard kind == .folder || (kind == .file && url.pathExtension.lowercased() == "code-workspace") else {
            throw WorkspaceError.message("请选择工程目录或 .code-workspace 文件。")
        }
    }
    static func codeArguments(_ url: URL) throws -> [String] {
        try validate(url)
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        // VS Code matches an existing workspace before applying the new-window policy to unopened targets.
        return ["--new-window", try FileKind.read(target) == .folder ? "--folder-uri" : "--file-uri", target.absoluteString]
    }
}

@MainActor
final class ProjectController: ObservableObject {
    @Published var selection: String?
    @Published var page = "工程入口"
    @Published var windows: [LiveWindow] = []
    @Published var notice = ""
    @Published var opening = false
    @Published var permission = AXIsProcessTrusted()
    var frontAppPID: pid_t?
    var didOpen: ((String)->Void)?
    let session = UUID().uuidString
    let store: WorkspaceStore
    private var bindings: [String: LiveWindow] = [:]
    init(store: WorkspaceStore) { self.store = store }
    var entries: [ProjectEntry] { store.data.projects ?? [] }
    var selected: ProjectEntry? { entries.first { $0.id == selection } }
    func status(_ entry: ProjectEntry) -> String {
        if entry.kind == "window" && entry.resource == nil {
            return liveBinding(entry) == nil ? "会话已失效 · 请重新绑定" : "窗口可切回"
        }
        if let resource = entry.resource, (try? resource.resolvedURL()) == nil { return "工程路径失效 · 请重新定位" }
        if liveBinding(entry) != nil { return "已绑定窗口" }
        if entry.kind == "application" { return NSRunningApplication.runningApplications(withBundleIdentifier: entry.appBundleID).isEmpty ? "未运行" : "正在运行" }
        return "打开时由 VS Code 按工程路径定位"
    }
    func liveBinding(_ entry: ProjectEntry) -> LiveWindow? {
        guard let bound = bindings[entry.id], windows.contains(where: { CFEqual($0.element, bound.element) }) else { return nil }
        return bound
    }
    struct WindowOwner: Sendable {
        let pid: pid_t
        let bundle: String
        let name: String
    }
    static func owners() -> [WindowOwner] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, app.processIdentifier != getpid() else { return nil }
            return WindowOwner(pid: app.processIdentifier, bundle: app.bundleIdentifier ?? "", name: app.localizedName ?? "应用")
        }
    }
    private var scan: Task<[LiveWindow], Never>?
    func refreshInBackground(done: @escaping @MainActor () -> Void) {
        scan?.cancel()
        permission = AXIsProcessTrusted()
        guard permission else { windows = []; done(); return }
        let previous = windows, owners = Self.owners()
        let request = Task.detached(priority: .userInitiated) { Self.collect(owners, previous: previous) }
        scan = request
        Task { [weak self] in
            let result = await request.value
            guard let self, !request.isCancelled else { return }
            permission = AXIsProcessTrusted()
            windows = permission ? result : []
            done()
        }
    }

    func refreshWindows() {
        scan?.cancel()
        permission = AXIsProcessTrusted()
        guard permission else { windows = []; return }
        windows = Self.collect(Self.owners(), previous: windows)
    }
    nonisolated private static func collect(_ owners: [WindowOwner], previous: [LiveWindow]) -> [LiveWindow] {
        var result: [LiveWindow] = []
        for app in owners {
            if Task.isCancelled { break }
            let element = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(element, 0.2)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
                  let list = value as? [AXUIElement] else { continue }
            for window in list {
                if Task.isCancelled { return [] }
                AXUIElementSetMessagingTimeout(window, 0.18)
                let title = string(window, kAXTitleAttribute) ?? "未命名窗口"
                let oldID = previous.first { CFEqual($0.element, window) }?.id
                result.append(LiveWindow(id: oldID ?? UUID().uuidString, pid: app.pid,
                                         appBundleID: app.bundle, appName: app.name,
                                         title: title, document: string(window, kAXDocumentAttribute), element: window))
            }
        }
        return result
    }
    nonisolated private static func string(_ element: AXUIElement, _ key: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value as? String
    }
    func requestPermission() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    func chooseProject(replacing id: String? = nil) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.allowsMultipleSelection = false; panel.prompt = "选择工程"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do { try addProject(url, replacing: id) } catch { notice = error.localizedDescription }
        }
    }
    func addProject(_ url: URL, replacing id: String? = nil) throws {
        guard !store.isReadOnly else { throw WorkspaceError.message("工作空间为只读。") }
        try ProjectPaths.validate(url)
        let reference = try FileReference(url: url)
        if let id, let original = entries.first(where: { $0.id == id }) {
            var entry = original; entry.resource = reference; entry.kind = "project"; entry.appBundleID = "com.microsoft.VSCode"
            save(entry); bindings.removeValue(forKey: id)
        } else {
            if let existing = entries.first(where: { ($0.resource.flatMap { try? $0.resolvedURL() }).map { BeyondCompare.sameFile($0, url) } ?? false }) {
                selection = existing.id; return
            }
            let entry = ProjectEntry(title: url.deletingPathExtension().lastPathComponent, resource: reference)
            save(entry); selection = entry.id
        }
        page = "工程入口"
    }
    func save(_ entry: ProjectEntry) {
        store.update { data in
            if data.projects == nil { data.projects = [] }
            if let i = data.projects?.firstIndex(where: { $0.id == entry.id }) { data.projects?[i] = entry }
            else { data.projects?.append(entry) }
        }
    }
    func remove(_ entry: ProjectEntry) {
        store.update { $0.projects?.removeAll { $0.id == entry.id } }; bindings.removeValue(forKey: entry.id)
        if selection == entry.id { selection = nil }
    }
    func bind(_ window: LiveWindow, to entry: ProjectEntry) {
        guard window.appBundleID == entry.appBundleID else { notice = "请选择同一应用的目标窗口。"; return }
        bindings[entry.id] = window; notice = "已绑定当前会话窗口；应用重启后会按工程路径定位。"
    }
    func bookmark(_ window: LiveWindow, applicationOnly: Bool = false) {
        guard !store.isReadOnly, !window.appBundleID.isEmpty else { return }
        let entry = ProjectEntry(title: applicationOnly ? window.appName : window.title,
                                 kind: applicationOnly ? "application" : "window", appBundleID: window.appBundleID,
                                 windowSession: applicationOnly ? nil : session, windowID: applicationOnly ? nil : window.id)
        save(entry); selection = entry.id
        if !applicationOnly { bindings[entry.id] = window }
        page = "工程入口"
    }
    func captureCurrent() {
        refreshWindows(); page = "当前窗口"
        guard permission else { notice = "需要辅助功能权限才能读取当前窗口；仍可直接添加工程目录。"; return }
        guard let pid = frontAppPID else { notice = "未找到先前的前台应用，请从当前窗口列表选择。"; return }
        let app = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
           let focused, let window = windows.first(where: { CFEqual($0.element, focused) }) { bookmark(window) }
        else { notice = "未能确定当前窗口，请从列表选择；不会按相似标题猜测。" }
    }
    func activate(_ window: LiveWindow) async throws {
        guard AXIsProcessTrusted(), let app = NSRunningApplication(processIdentifier: window.pid),
              !app.isTerminated else { throw WorkspaceError.message("窗口或权限已失效，请刷新并重新绑定。") }
        let application = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(application, 0.3)
        _ = AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        app.activate(options: [])
        // Activation is asynchronous and can restore the app's previous window; raise after activation too.
        for _ in 0..<10 {
            _ = AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            let raised = AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
            var focused: CFTypeRef?
            if app.isActive, raised == .success,
               AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &focused) == .success,
               let focused, CFEqual(focused, window.element) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw WorkspaceError.message("系统未确认目标窗口获得焦点，请重试或重新绑定。")
    }
    func codeApp() throws -> URL {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode") else {
            throw WorkspaceError.message("未安装 Visual Studio Code。")
        }
        return app
    }
    func open(_ entry: ProjectEntry, failure: (@MainActor (String) -> Void)? = nil, completion: @escaping @MainActor @Sendable () -> Void) {
        guard !opening else { return }
        let completed: @MainActor @Sendable () -> Void = { [weak self] in
            self?.didOpen?(entry.id)
            completion()
        }
        if bindings[entry.id] != nil { refreshWindows() }
        do {
            if let bound = liveBinding(entry) {
                opening = true
                Task {
                    defer { opening = false }
                    do { try await activate(bound); notice = "已切回绑定窗口"; completed() }
                    catch { notice = error.localizedDescription; failure?(notice) }
                }
                return
            }
            if entry.kind == "window", entry.resource == nil { throw WorkspaceError.message("临时窗口已失效，请重新绑定或补充工程路径。") }
            if entry.kind == "application" {
                let saved = try? entry.resource?.resolvedURL()
                let exact = saved.flatMap { Bundle(url: $0)?.bundleIdentifier == entry.appBundleID ? $0 : nil }
                guard let app = exact ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.appBundleID) else { throw WorkspaceError.message("应用已卸载，请重新添加。") }
                let configuration = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.openApplication(at: app, configuration: configuration) { [weak self] _, error in
                    Task { @MainActor in
                        if let error { self?.notice = error.localizedDescription; failure?(error.localizedDescription) } else { completed() }
                    }
                }
                return
            }
            guard let resource = entry.resource else { throw WorkspaceError.message("请绑定工程路径。") }
            let url = try resource.resolvedURL(), arguments = try ProjectPaths.codeArguments(url)
            let cli = try codeApp().appendingPathComponent("Contents/Resources/app/bin/code")
            guard FileManager.default.isExecutableFile(atPath: cli.path) else { throw WorkspaceError.message("VS Code 命令行入口不可用，请检查安装。") }
            opening = true
            notice = "正在请求 VS Code 打开或切回工程…"
            Task {
                defer { opening = false }
                do {
                    let result = try await ProcessRunner.run(executable: cli.path, arguments: arguments)
                    guard result.exitCode == 0 else { throw WorkspaceError.message(result.output) }
                    notice = "已请求 VS Code 定位工程；已打开的同一路径优先复用，否则新建窗口。"
                    completed()
                } catch { notice = error.localizedDescription; failure?(notice) }
            }
        } catch { notice = error.localizedDescription; failure?(notice) }
    }
}
