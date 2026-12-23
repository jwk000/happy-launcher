import Carbon.HIToolbox
import SwiftUI

struct DictationShortcutControl: View {
    @ObservedObject var hotKey: GlobalHotKey
    var search = false
    var shot = false
    var handoff = false
    var assistant = false
    private var error: String { assistant ? hotKey.assistantError : handoff ? hotKey.handoffError : shot ? hotKey.shotError : search ? hotKey.searchError : hotKey.dictationError }
    @State private var monitor: Any?
    @State private var invalidKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Label("全局快捷键", systemImage: "keyboard").font(.headline)
                Spacer()
                Text(assistant ? hotKey.assistantChoice.title : handoff ? hotKey.handoffChoice.title : shot ? hotKey.shotChoice.title : search ? hotKey.searchChoice.title : hotKey.dictationChoice.title).fontWeight(.medium)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                if monitor != nil {
                    Button("取消", action: endCapture)
                } else {
                    Button("录制快捷键", action: beginCapture)
                    Menu {
                        Button(assistant ? "恢复默认  ⌃ ⌥ L" : handoff ? "恢复默认  ⌃ ⌥ J" : shot ? "恢复默认  ⌃ ⌥ A" : search ? "恢复默认  ⌃ ⌥ K" : "恢复默认  ⌃ ⌥ V") { apply(assistant ? .controlOptionL : handoff ? .controlOptionJ : shot ? .controlOptionA : search ? .controlOptionK : .controlOptionV) }
                        Button("关闭快捷键") { apply(.disabled) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("快捷键选项")
                }
            }
            if monitor != nil {
                Text("请按组合键，包含 ⌃ Control、⌥ Option 或 ⇧⌘。按 Esc 取消。")
                    .foregroundStyle(invalidKey ? Color.orange : Color.launcherAccent)
            } else {
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                Text(assistant ? "在任意应用呼出或收起小乐助手。" : handoff ? "在任意应用呼出或收起悬浮接力盘。" : shot ? "在任意应用截屏后贴在桌面，Esc 取消。" : search ? "在任意应用呼出或收起紧凑搜索窗，也可以从菜单栏和小乐打开。" : hotKey.dictationActive
                     ? "在任意应用按一次开始录音，再按一次停止。"
                     : "可从管理中心、菜单栏或开始屏幕右上角的麦克风使用语音转文字。")
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear(perform: endCapture)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in endCapture() }
    }

    private func beginCapture() {
        guard monitor == nil else { return }
        invalidKey = false
        // Already registered Carbon shortcuts bypass the local keyDown monitor.
        hotKey.captureShortcut = apply
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { event in
            if event.type != .keyDown { endCapture(); return event }
            if event.isARepeat { return nil }
            if event.keyCode == kVK_Escape { endCapture(); return nil }
            if let key = DictationShortcut.capture(keyCode: event.keyCode, flags: event.modifierFlags) {
                apply(key)
            } else {
                invalidKey = true
            }
            return nil
        }
    }

    private func apply(_ shortcut: DictationShortcut) {
        endCapture()
        if assistant { hotKey.registerAssistant(shortcut) } else if handoff { hotKey.registerHandoff(shortcut) } else if shot { hotKey.registerShot(shortcut) } else if search { hotKey.registerSearch(shortcut) } else { hotKey.registerDictation(shortcut) }
    }

    private func endCapture() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        hotKey.captureShortcut = nil
    }
}
