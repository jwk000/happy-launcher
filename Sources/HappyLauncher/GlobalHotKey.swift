import AppKit
import Carbon

// Carbon hot keys do not require Accessibility or Input Monitoring permission.
enum HotKeyChoice: String, CaseIterable {
    case controlSpace, optionSpace, controlOptionSpace, controlShiftSpace, disabled

    // Earlier releases wrote optionSpace even when the user never chose a shortcut.
    static func startupChoice(in defaults: UserDefaults) -> Self {
        let saved = Self(rawValue: defaults.string(forKey: "globalHotKey") ?? "")
        if saved == .optionSpace && !defaults.bool(forKey: "hasChosenStartShortcut") { return .controlSpace }
        return saved ?? .controlSpace
    }

    var title: String {
        switch self {
        case .controlSpace: "Ctrl + Space"
        case .optionSpace: "⌥ Space"
        case .controlOptionSpace: "⌃ ⌥ Space"
        case .controlShiftSpace: "⌃ ⇧ Space"
        case .disabled: "关闭"
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .controlSpace: UInt32(controlKey)
        case .optionSpace: UInt32(optionKey)
        case .controlOptionSpace: UInt32(controlKey | optionKey)
        case .controlShiftSpace: UInt32(controlKey | shiftKey)
        case .disabled: 0
        }
    }
}

struct DictationShortcut: Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    static let disabled = Self(keyCode: 0, modifiers: 0)
    static let controlOptionL = Self(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(controlKey | optionKey))
    static let controlOptionJ = Self(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(controlKey | optionKey))
    static let controlOptionA = Self(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))
    static let controlOptionK = Self(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey))
    static let controlOptionV = Self(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | optionKey))
    static let controlShiftV = Self(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(controlKey | shiftKey))

    // Store physical keys, so switching input methods doesn't change the shortcut.
    private static let keyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_Grave: "`", kVK_Space: "Space",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
        kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"
    ]
    private static let flags: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]

    static func capture(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Self? {
        let modifiers = Self.flags.reduce(UInt32(0)) { flags.contains($1.0) ? $0 | UInt32($1.1) : $0 }
        let shortcut = Self(keyCode: UInt32(keyCode), modifiers: modifiers)
        return shortcut.isValid ? shortcut : nil
    }

    private var isValid: Bool {
        let mask = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        return Self.keyNames[Int(keyCode)] != nil && modifiers & ~mask == 0
            && (modifiers & UInt32(controlKey | optionKey) != 0 || modifiers == UInt32(cmdKey | shiftKey))
    }

    var title: String {
        guard self != .disabled, let name = Self.keyNames[Int(keyCode)] else { return "已关闭" }
        let symbols = Self.flags.compactMap { modifiers & UInt32($0.1) != 0 ? $0.2 : nil }
        return (symbols + [name]).joined(separator: " ")
    }

    var rawValue: String {
        self == .disabled ? "disabled" : "\(keyCode):\(modifiers)"
    }

    static func startupChoice(in defaults: UserDefaults, search: Bool = false, shot: Bool = false, handoff: Bool = false, assistant: Bool = false) -> Self {
        let fallback = assistant ? Self.controlOptionL : handoff ? Self.controlOptionJ : shot ? Self.controlOptionA : search ? Self.controlOptionK : Self.controlOptionV
        let saved = defaults.string(forKey: assistant ? "assistantShortcut" : handoff ? "handoffShortcut" : shot ? "shotShortcut" : search ? "searchShortcut" : "dictationShortcut") ?? ""
        switch saved {
        case "disabled": return .disabled
        case "controlShiftV": return .controlShiftV
        case "controlOptionV": return .controlOptionV
        case "": return fallback
        default:
            let fields = saved.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 2, let code = UInt32(fields[0]), let modifiers = UInt32(fields[1]) else { return fallback }
            let shortcut = Self(keyCode: code, modifiers: modifiers)
            return shortcut.isValid ? shortcut : fallback
        }
    }
}

@MainActor
final class GlobalHotKey: ObservableObject {
    @Published private(set) var choice: HotKeyChoice = .disabled
    @Published private(set) var errorMessage = ""
    var onActivate: (() -> Void)?
    var onAssistant: (() -> Void)?
    @Published private(set) var assistantChoice = DictationShortcut.disabled
    @Published private(set) var assistantError = ""
    private var assistantRef: EventHotKeyRef?
    var onHandoff: (() -> Void)?
    @Published private(set) var handoffChoice = DictationShortcut.disabled
    @Published private(set) var handoffError = ""
    private var handoffRef: EventHotKeyRef?
    var onShot: (() -> Void)?
    @Published private(set) var shotChoice = DictationShortcut.disabled
    @Published private(set) var shotError = ""
    private var shotRef: EventHotKeyRef?
    var onSearch: (() -> Void)?
    @Published private(set) var searchChoice = DictationShortcut.disabled
    @Published private(set) var searchError = ""
    private var searchRef: EventHotKeyRef?
    var onDictate: (() -> Void)?
    var captureShortcut: ((DictationShortcut) -> Void)?
    private let defaults: UserDefaults
    var dictationActive: Bool { dictationRef != nil }

    init(defaults: UserDefaults = VaultPreferences.current) {
        self.defaults = defaults
    }

    @Published private(set) var dictationChoice = DictationShortcut.disabled
    @Published private(set) var dictationError = ""
    private var dictationRef: EventHotKeyRef?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    func start() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == 0x484C4E43, (1...6).contains(id.id) else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                let keys = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
                if let capture = keys.captureShortcut {
                    capture(id.id == 1 ? DictationShortcut(keyCode: UInt32(kVK_Space), modifiers: keys.choice.modifiers)
                                       : id.id == 2 ? keys.dictationChoice : id.id == 3 ? keys.searchChoice : id.id == 4 ? keys.shotChoice : id.id == 5 ? keys.handoffChoice : keys.assistantChoice)
                } else if id.id == 1 { keys.onActivate?() } else if id.id == 2 { keys.onDictate?() } else if id.id == 3 { keys.onSearch?() } else if id.id == 4 { keys.onShot?() } else if id.id == 5 { keys.onHandoff?() } else { keys.onAssistant?() }
            }
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        guard status == noErr else {
            errorMessage = "无法注册快捷键监听（\(status)）"
            assistantError = errorMessage
            handoffError = errorMessage
            shotError = errorMessage
            searchError = errorMessage
            dictationError = errorMessage
            return
        }
        register(.startupChoice(in: defaults), saveChoice: false)
        registerDictation(.startupChoice(in: defaults), saveChoice: false)
        registerSearch(.startupChoice(in: defaults, search: true), saveChoice: false)
        registerShot(.startupChoice(in: defaults, shot: true), saveChoice: false)
        registerHandoff(.startupChoice(in: defaults,handoff:true), saveChoice:false)
        registerAssistant(.startupChoice(in: defaults,assistant:true), saveChoice:false)
    }

    func registerAssistant(_ newChoice: DictationShortcut, saveChoice: Bool = true) {
        assistantError = ""
        if newChoice == assistantChoice && assistantRef != nil { return }
        var newRef: EventHotKeyRef?
        if newChoice != .disabled {
            if (handoffRef != nil && newChoice == handoffChoice) || (shotRef != nil && newChoice == shotChoice) || (dictationActive && newChoice == dictationChoice) || (searchRef != nil && newChoice == searchChoice) ||
                (hotKeyRef != nil && newChoice.keyCode == kVK_Space && newChoice.modifiers == choice.modifiers) {
                assistantError = "此快捷键已用于其他功能，请换一个快捷键。"
                return
            }
            let id = EventHotKeyID(signature: 0x484C4E43, id: 6)
            guard RegisterEventHotKey(newChoice.keyCode, newChoice.modifiers, id, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &newRef) == noErr else {
                assistantError = "\(newChoice.title) 不可用，请更换组合或使用菜单栏。"
                return
            }
        }
        if let assistantRef { UnregisterEventHotKey(assistantRef) }
        assistantRef = newRef
        assistantChoice = newChoice
        if saveChoice { defaults.set(newChoice.rawValue, forKey: "assistantShortcut") }
    }

    func registerHandoff(_ newChoice: DictationShortcut, saveChoice: Bool = true) {
        if assistantRef != nil && newChoice == assistantChoice { handoffError = "该快捷键已用于小乐助手。"; return }
        handoffError = ""
        if newChoice == handoffChoice && handoffRef != nil { return }
        var newRef: EventHotKeyRef?
        if newChoice != .disabled {
            if (shotRef != nil && newChoice == shotChoice) || (dictationActive && newChoice == dictationChoice) || (searchRef != nil && newChoice == searchChoice) ||
                (hotKeyRef != nil && newChoice.keyCode == kVK_Space && newChoice.modifiers == choice.modifiers) {
                handoffError = "此快捷键已用于其他功能，请换一个快捷键。"
                return
            }
            let id = EventHotKeyID(signature: 0x484C4E43, id: 5)
            guard RegisterEventHotKey(newChoice.keyCode, newChoice.modifiers, id, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &newRef) == noErr else {
                handoffError = "\(newChoice.title) 不可用，请更换组合或使用菜单栏。"
                return
            }
        }
        if let handoffRef { UnregisterEventHotKey(handoffRef) }
        handoffRef = newRef
        handoffChoice = newChoice
        if saveChoice { defaults.set(newChoice.rawValue, forKey: "handoffShortcut") }
    }

    func registerShot(_ newChoice: DictationShortcut, saveChoice: Bool = true) {
        if assistantRef != nil && newChoice == assistantChoice { shotError = "该快捷键已用于小乐助手。"; return }
        if handoffRef != nil && newChoice == handoffChoice { shotError = "该快捷键已用于接力盘。"; return }
        shotError = ""
        if newChoice == shotChoice && shotRef != nil { return }
        var newRef: EventHotKeyRef?
        if newChoice != .disabled {
            if (dictationActive && newChoice == dictationChoice) || (searchRef != nil && newChoice == searchChoice) ||
                (hotKeyRef != nil && newChoice.keyCode == kVK_Space && newChoice.modifiers == choice.modifiers) {
                shotError = "此快捷键已用于其他功能，请换一个快捷键。"
                return
            }
            let id = EventHotKeyID(signature: 0x484C4E43, id: 4)
            guard RegisterEventHotKey(newChoice.keyCode, newChoice.modifiers, id, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &newRef) == noErr else {
                shotError = "\(newChoice.title) 不可用，请更换组合或使用菜单栏。"
                return
            }
        }
        if let shotRef { UnregisterEventHotKey(shotRef) }
        shotRef = newRef
        shotChoice = newChoice
        if saveChoice { defaults.set(newChoice.rawValue, forKey: "shotShortcut") }
    }

    func registerSearch(_ newChoice: DictationShortcut, saveChoice: Bool = true) {
        if assistantRef != nil && newChoice == assistantChoice { searchError = "该快捷键已用于小乐助手。"; return }
        if handoffRef != nil && newChoice == handoffChoice { searchError = "该快捷键已用于接力盘。"; return }
        searchError = ""
        if shotRef != nil && newChoice == shotChoice { searchError = "该快捷键已用于截图。"; return }
        if newChoice == searchChoice && searchRef != nil { return }
        var newRef: EventHotKeyRef?
        if newChoice != .disabled {
            if (dictationActive && newChoice == dictationChoice) ||
                (hotKeyRef != nil && newChoice.keyCode == kVK_Space && newChoice.modifiers == choice.modifiers) {
                searchError = "该组合已用于开始屏幕或语音，请换一个快捷键。"
                return
            }
            let id = EventHotKeyID(signature: 0x484C4E43, id: 3)
            guard RegisterEventHotKey(newChoice.keyCode, newChoice.modifiers, id, GetApplicationEventTarget(),
                                      UInt32(kEventHotKeyExclusive), &newRef) == noErr else {
                searchError = "\(newChoice.title) 不可用，请更换组合或使用菜单栏。"
                return
            }
        }
        if let searchRef { UnregisterEventHotKey(searchRef) }
        searchRef = newRef
        searchChoice = newChoice
        if saveChoice { defaults.set(newChoice.rawValue, forKey: "searchShortcut") }
    }

    func registerDictation(_ newChoice: DictationShortcut, saveChoice: Bool = true) {
        if assistantRef != nil && newChoice == assistantChoice { dictationError = "该快捷键已用于小乐助手。"; return }
        if handoffRef != nil && newChoice == handoffChoice { dictationError = "该快捷键已用于接力盘。"; return }
        dictationError = ""
        if shotRef != nil && newChoice == shotChoice { dictationError = "该快捷键已用于截图。"; return }
        if searchRef != nil && newChoice == searchChoice {
            dictationError = "该快捷键已用于万能搜索，请换一组快捷键。"
            return
        }
        if newChoice == dictationChoice && dictationActive { return }
        var newRef: EventHotKeyRef?
        if newChoice != .disabled {
            if hotKeyRef != nil && newChoice.keyCode == kVK_Space && newChoice.modifiers == choice.modifiers {
                dictationError = "\(newChoice.title) 已用于打开开始屏幕，请换一组快捷键。"
                return
            }
            let id = EventHotKeyID(signature: 0x484C4E43, id: 2)
            let status = RegisterEventHotKey(newChoice.keyCode, newChoice.modifiers, id, GetApplicationEventTarget(),
                                            UInt32(kEventHotKeyExclusive), &newRef)
            guard status == noErr else {
                dictationError = "\(newChoice.title) 不可用，可能已被占用。请更换组合或使用菜单栏。"
                return
            }
        }
        // Keep the previous binding live until Carbon accepts the replacement.
        if let dictationRef { UnregisterEventHotKey(dictationRef) }
        dictationRef = newRef
        dictationChoice = newChoice
        if saveChoice { defaults.set(newChoice.rawValue, forKey: "dictationShortcut") }
    }

    func register(_ newChoice: HotKeyChoice, saveChoice: Bool = true) {
        if assistantRef != nil && assistantChoice.keyCode == kVK_Space && assistantChoice.modifiers == newChoice.modifiers { errorMessage = "该快捷键已用于小乐助手。"; return }
        if handoffRef != nil && handoffChoice.keyCode == kVK_Space && handoffChoice.modifiers == newChoice.modifiers { errorMessage = "该快捷键已用于接力盘。"; return }
        if shotRef != nil && shotChoice.keyCode == kVK_Space && shotChoice.modifiers == newChoice.modifiers { errorMessage = "该快捷键已用于截图。"; return }
        if searchRef != nil && searchChoice.keyCode == kVK_Space && searchChoice.modifiers == newChoice.modifiers {
            errorMessage = "该快捷键已用于万能搜索，请换一组快捷键。"
            return
        }
        if dictationActive && dictationChoice.keyCode == kVK_Space && dictationChoice.modifiers == newChoice.modifiers {
            errorMessage = "该快捷键已用于语音转文字，请换一组快捷键。"
            return
        }
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        choice = newChoice
        errorMessage = ""
        if newChoice != .disabled {
            let id = EventHotKeyID(signature: 0x484C4E43, id: 1)
            // A shared Control-Space registration can open two overlays on the same key press.
            let options = newChoice == .controlSpace ? UInt32(kEventHotKeyExclusive) : 0
            let status = RegisterEventHotKey(UInt32(kVK_Space), newChoice.modifiers, id, GetApplicationEventTarget(), options, &hotKeyRef)
            guard status == noErr else {
                errorMessage = newChoice == .controlSpace
                    ? "Ctrl + Space 被占用，请检查其他应用或系统输入法快捷键，或换一组快捷键。"
                    : "快捷键不可用，可能已被占用，请换一组（\(status)）"
                return
            }
        }
        if saveChoice {
            defaults.set(newChoice.rawValue, forKey: "globalHotKey")
            defaults.set(true, forKey: "hasChosenStartShortcut")
        }
    }

    func stop() {
        if let assistantRef { UnregisterEventHotKey(assistantRef) }
        assistantRef = nil
        if let handoffRef { UnregisterEventHotKey(handoffRef) }
        handoffRef = nil
        if let shotRef { UnregisterEventHotKey(shotRef) }
        shotRef = nil
        if let searchRef { UnregisterEventHotKey(searchRef) }
        searchRef = nil
        if let dictationRef { UnregisterEventHotKey(dictationRef) }
        dictationRef = nil
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }
}

@MainActor
enum SelectionInput {
    static func read(_ pasteboard: NSPasteboard) -> CommandInput {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let legacyFiles = pasteboard.propertyList(forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] ?? []
        let paths = urls.isEmpty ? legacyFiles : urls.map(\.path)
        return CommandInput(text: paths.isEmpty ? (pasteboard.string(forType: .string) ?? "") : "", files: paths)
    }
}
