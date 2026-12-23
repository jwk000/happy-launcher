import AppKit
import UniformTypeIdentifiers

@MainActor
enum BackupPanel {
    static var type: UTType { UTType(filenameExtension: "hlbackup") ?? .data }
    private static var restartRequested = false
    private static let flag = "--restore-after"

    private final class CopyCodeButton: NSButton {
        var code = ""

        @objc func copyCode() {
            let board = NSPasteboard.general
            let item = NSPasteboardItem()
            item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            item.setString(code, forType: .string)
            board.prepareForNewContents(with: .currentHostOnly)
            guard board.writeObjects([item]) else { title = "复制失败"; return }
            title = "已复制"
            let change = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                if NSPasteboard.general.changeCount == change { NSPasteboard.general.clearContents() }
            }
        }
    }

    static func newBackupPassword() -> String? {
        let alert = NSAlert()
        alert.messageText = "请单独保存这份备份的恢复码"
        alert.informativeText = "恢复时需要输入下方恢复码。应用不会保存，丢失后无法找回。复制后请在 60 秒内粘贴到密码管理器。"
        let code = PortableBackup.recoveryCode()
        let label = NSTextField(labelWithString: code)
        label.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
        let copy = CopyCodeButton(title: "复制", target: nil, action: #selector(CopyCodeButton.copyCode))
        copy.target = copy
        copy.code = code
        let row = NSStackView(views: [label, copy])
        row.frame.size = row.fittingSize
        alert.accessoryView = row
        alert.addButton(withTitle: "已保存恢复码，开始备份").keyEquivalent = ""
        alert.addButton(withTitle: "自设密码…")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return code
        case .alertSecondButtonReturn: return prompt(creating: true)
        default: return nil
        }
    }

    static func prompt(creating: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = creating ? "设置独立的备份恢复密码" : "输入恢复码或备份密码"
        alert.informativeText = creating
            ? "至少 12 个字符。此密码仅用于本次备份，应用不会保存。请与备份文件分开保管，遗忘后无法找回。"
            : "使用创建这份备份时保存的恢复码或自设密码。无需原电脑的登录密码或钥匙串。"
        alert.addButton(withTitle: creating ? "加密并保存" : "继续")
        alert.addButton(withTitle: "取消")
        let first = NSSecureTextField(frame: NSRect(x: 0, y: creating ? 36 : 0, width: 320, height: 26))
        first.placeholderString = creating ? "备份恢复密码" : "恢复码或备份密码"
        let second = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        second.placeholderString = "再次输入恢复密码"
        let fields = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: creating ? 62 : 26))
        fields.addSubview(first)
        if creating { fields.addSubview(second); first.nextKeyView = second }
        alert.accessoryView = fields
        alert.window.initialFirstResponder = first
        defer { first.stringValue = ""; second.stringValue = "" }
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                if creating { try PortableBackup.validate(first.stringValue, confirmation: second.stringValue) }
                else if first.stringValue.isEmpty { throw WorkspaceError.message("请输入恢复密码。") }
                return first.stringValue
            } catch { alert.informativeText = error.localizedDescription }
        }
        return nil
    }

    static func restart() {
        restartRequested = true
        NSApp.terminate(nil)
        restartRequested = false // termination was cancelled
    }

    // Start only after normal termination checks have completed. No backup path
    // or password crosses a process boundary. Never replace an open SQLite file.
    static func prepareRestartIfNeeded() throws {
        guard restartRequested else { return }
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var args = ["-n"]
        if let dir = ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_DATA_DIR"] {
            args += ["--env", "HAPPY_LAUNCHER_DATA_DIR=" + dir]
        }
        launch.arguments = args + [Bundle.main.bundlePath, "--args", flag, String(getpid())]
        try launch.run()
    }

    static func requestedOnLaunch() -> Bool {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count,
              let pid = pid_t(args[i + 1]), pid > 0, pid != getpid() else { return false }
        let deadline = Date().addingTimeInterval(10)
        while let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == Bundle.main.bundleIdentifier, !app.isTerminated,
              Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return true
    }

    @discardableResult static func restore() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "从密码备份恢复"
        panel.message = "请选择自己导出的 .hlbackup 文件。备份可能包含可执行的命令和插件。"
        panel.allowedContentTypes = [type]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        while let password = prompt(creating: false) {
            let confirm = NSAlert()
            confirm.alertStyle = .warning
            confirm.messageText = "确认替换本机全部数据？"
            confirm.informativeText = "将使用「\(url.lastPathComponent)」替换本机数据库，不会合并。未另行备份的本机更改将丢失。密码或文件校验失败时保留原数据。"
            confirm.addButton(withTitle: "取消")
            confirm.addButton(withTitle: "替换并恢复").hasDestructiveAction = true
            guard confirm.runModal() == .alertSecondButtonReturn else { return false }
            do {
                try PortableBackup.restore(from: url, password: password, into: AppPaths.dataDirectory)
                let alert = NSAlert()
                alert.messageText = "已恢复加密数据库"
                alert.informativeText = "已绑定本机钥匙串。外部账号、文件权限和设备连接可能需要重新授权。"
                alert.runModal()
                return true
            } catch {
                let alert = NSAlert()
                alert.messageText = "恢复失败"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "重新输入密码")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return false }
            }
        }
        return false
    }
}
