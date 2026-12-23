import AppKit
import Carbon.HIToolbox

@MainActor
final class DictationPaste: ObservableObject {
    enum Outcome: Equatable {
        case manual, needsPermission, focusChanged, clipboardChanged, sent

        var message: String {
            switch self {
            case .manual: "已复制，按 ⌘V 粘贴"
            case .needsPermission: "已复制，自动粘贴需辅助功能权限"
            case .focusChanged: "焦点已变，已复制，按 ⌘V 粘贴"
            case .clipboardChanged: "剪贴板已变，请再次复制"
            case .sent: "已复制并发送粘贴快捷键"
            }
        }
    }

    private static let key = "dictationAutoPaste"
    private let defaults: UserDefaults
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Self.key)
            if !enabled { reset() }
        }
    }

    struct Target {
        let isFocused: () -> Bool
        let paste: () -> Bool
    }

    private let trusted: () -> Bool
    private let capture: @MainActor () -> Target?
    private var target: Target?
    private var missingPermission = false

    init(defaults: UserDefaults = VaultPreferences.current, trusted: @escaping () -> Bool = AXIsProcessTrusted,
         capture: @escaping @MainActor () -> Target? = DictationPaste.focusedTarget) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.key) as? Bool ?? true
        self.trusted = trusted
        self.capture = capture
    }

    func prepare() {
        reset()
        guard enabled else { return }
        missingPermission = !trusted()
        if !missingPermission { target = capture() }
    }

    func reset() {
        target = nil
        missingPermission = false
    }

    func finish(pasteboard: NSPasteboard, text: String) -> Outcome {
        defer { reset() }
        guard enabled else { return .manual }
        if missingPermission { return .needsPermission }
        guard let target else { return .manual }
        guard trusted() else { return .needsPermission }
        let revision = pasteboard.changeCount
        guard target.isFocused() else { return .focusChanged }
        guard pasteboard.changeCount == revision, pasteboard.string(forType: .string) == text,
              pasteboard.string(forType: WorkspaceStore.ownCopyType) == "1" else { return .clipboardChanged }
        return target.paste() ? .sent : .manual
    }

    // Never activate an old window or send a global keystroke to an unknown recipient.
    private static func focusedTarget() -> Target? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        let pid = app.processIdentifier
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let field = focusedField(in: application) else { return nil }
        let selection = attribute(field, kAXSelectedTextRangeAttribute)
        return Target(isFocused: {
            guard app.isActive, !app.isTerminated, let current = focusedField(in: application),
                  CFEqual(field, current) else { return false }
            if let selection {
                guard let range = attribute(current, kAXSelectedTextRangeAttribute), CFEqual(selection, range) else { return false }
            }
            return true
        }, paste: {
            guard app.isActive, !app.isTerminated,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else { return false }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
            return true
        })
    }

    private static func focusedField(in application: AXUIElement) -> AXUIElement? {
        guard let value = attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let field = value as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.2)
        guard let role = attribute(field, kAXRoleAttribute) as? String,
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole else { return nil }
        guard [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
                || attribute(field, "AXEditable") as? Bool == true else { return nil }
        return field
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }
}
