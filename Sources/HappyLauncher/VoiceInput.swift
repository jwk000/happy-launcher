import AppKit
import SwiftUI

/// A draft belongs to one editor, even when AppKit reuses the window's field editor.
@MainActor
final class VoiceEdit {
    weak var editor: NSTextView?
    private weak var field: NSTextField?
    private let isField: Bool
    private let original: String
    private let selection: NSRange
    private let replaced: NSAttributedString
    private let attributes: [NSAttributedString.Key: Any]
    private var displayed: String
    private var draftRange: NSRange

    init?(_ view: NSTextView, field: NSTextField? = nil) {
        let range = view.selectedRange()
        guard let storage = view.textStorage, view.isEditable, !view.hasMarkedText(), view.selectedRanges.count == 1,
              Range(range, in: view.string) != nil, !(field is NSSecureTextField) else { return nil }
        self.field = field
        isField = view.isFieldEditor
        editor = view
        original = view.string
        displayed = view.string
        selection = range
        replaced = storage.attributedSubstring(from: range)
        attributes = view.typingAttributes
        draftRange = range
    }

    func matches(_ view: NSTextView, source: String) -> Bool {
        editor === view && original == source && displayed == view.string
    }

    private var validEditor: NSTextView? {
        guard let editor, editor.isEditable, !editor.hasMarkedText(),
              !isField || field?.currentEditor() === editor,
              editor.string == displayed else { return nil }
        return editor
    }

    // Preview through text storage only. Delegate callbacks, undo and autosave receive
    // one normal insertion on commit, never the intermediate speech hypotheses.
    @discardableResult
    func preview(_ value: String) -> Bool {
        guard let view = validEditor, !value.isEmpty else { return false }
        // Empty editors have no preceding glyph to inherit font or color from.
        var style = attributes
        style[.foregroundColor] = NSColor.labelColor
        let draft = NSAttributedString(string: value, attributes: style)
        view.textStorage?.replaceCharacters(in: draftRange, with: draft)
        draftRange.length = value.utf16.count
        displayed = view.string
        let caret = NSRange(location: NSMaxRange(draftRange), length: 0)
        view.setSelectedRange(caret)
        view.scrollRangeToVisible(caret)
        return true
    }

    @discardableResult
    func finish(_ value: String?) -> Bool {
        guard let view = validEditor else { return false }
        if draftRange != selection || displayed != original {
            view.textStorage?.replaceCharacters(in: draftRange, with: replaced)
        }
        view.setSelectedRange(selection)
        view.typingAttributes = attributes
        if let value, !value.isEmpty {
            view.breakUndoCoalescing()
            view.insertText(value, replacementRange: selection)
            view.breakUndoCoalescing()
        }
        return true
    }
}

@MainActor @Observable
final class VoiceInput {
    static let shared = VoiceInput()
    let session: Dictation
    private(set) weak var target: VoiceAnchor?
    private var edit: VoiceEdit?
    private(set) var phase: Dictation.Phase = .ready
    private var monitor: Any?
    var active: Bool { target != nil }

    init(session: Dictation = Dictation()) {
        self.session = session
        session.inlineInput = true
        session.onDraft = { [weak self] text in self?.preview(text) }
        session.onPhase = { [weak self] phase in self?.update(phase) }
    }

    func status(for editor: NSTextView?) -> String? {
        guard let editor, edit?.editor === editor else { return nil }
        switch phase {
        case .authorizing: return "正在准备麦克风…"
        case .recording: return "正在听 · 点停止写入，Esc 取消"
        case .transcribing: return "正在转写 · Esc 取消"
        default: return nil
        }
    }

    func isPreviewing(_ view: NSTextView, source: String) -> Bool {
        edit?.matches(view, source: source) == true
    }

    func start(_ anchor: VoiceAnchor, local: Bool) {
        guard attach(to: anchor) else { return }
        session.localOnly = local
        session.toggle()
    }

    func attach(to anchor: VoiceAnchor) -> Bool {
        if active { cancel() }
        guard let view = anchor.focus(), let edit = VoiceEdit(view, field: anchor.field) else {
            anchor.problem = "请先结束拼音输入，或重新选中编辑位置"
            return false
        }
        anchor.problem = nil
        self.edit = edit
        target = anchor
        // Roll back the preview before an ordinary key or click can commit it.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let target = self.target else { return event }
            if event.type != .keyDown, target.containsButton(event) { return event }
            self.cancel()
            return event.type == .keyDown && event.keyCode == 53 ? nil : event
        }
        return true
    }

    func toggle() {
        if phase == .recording { session.toggle() }
        else { cancel() }
    }

    func handleShortcut(in window: NSWindow?) -> Bool {
        if active { toggle(); return true }
        guard let window, let editor = window.firstResponder as? NSTextView, editor.isEditable else { return false }
        if let anchor = VoiceAnchor.focused(in: window.contentView, editor: editor) {
            start(anchor, local: true)
        } else {
            // An unregistered editor can be a secure field. Never forward it to global dictation.
            NSSound.beep()
        }
        return true
    }

    private func preview(_ text: String) {
        guard !text.isEmpty, let edit else { return }
        if !isCurrent || !edit.preview(text) { cancel() }
    }

    private var isCurrent: Bool {
        guard let target, let window = target.window, window.isVisible,
              let editor = edit?.editor, window.firstResponder === editor else { return false }
        return target.owns(editor)
    }

    private func update(_ phase: Dictation.Phase) {
        guard let target else { return }
        self.phase = phase
        switch phase {
        case .finished: end(isCurrent ? session.text : nil)
        case .denied: target.problem = "请在系统设置中允许 HappyLauncher 使用麦克风"; cancel()
        case .failed(let message): target.problem = message; cancel()
        default: break
        }
    }

    func cancel() { end(nil) }

    private func end(_ result: String?) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        let pending = edit
        edit = nil
        target = nil
        phase = .ready
        session.cancel()
        pending?.finish(result)
    }
}

/// Track the actual bounds of the editor and its microphone without intercepting clicks.
@MainActor
class VoiceMarkerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class VoiceAnchor: VoiceMarkerView {
    let button = VoiceMarkerView()
    weak var field: NSTextField?
    var report: ((String?) -> Void)?
    var problem: String? { didSet { report?(problem) } }

    static func focused(in root: NSView?, editor: NSTextView) -> VoiceAnchor? {
        guard let root, !root.isHidden else { return nil }
        if let anchor = root as? VoiceAnchor, anchor.owns(editor) { return anchor }
        for child in root.subviews {
            if let match = focused(in: child, editor: editor) { return match }
        }
        return nil
    }

    private func control() -> NSView? {
        // Unclipped hosting views can report the entire window as visibleRect.
        let region = bounds.intersection(visibleRect)
        guard let root = window?.contentView, !region.isEmpty else { return nil }
        let point = convert(NSPoint(x: region.midX, y: region.midY), to: root.superview)
        var view = root.hitTest(point)
        while let current = view {
            if let field = current as? NSTextField { return field }
            if let scroll = current as? NSScrollView, let text = scroll.documentView as? NSTextView,
               !text.isFieldEditor { return text }
            if let text = current as? NSTextView, !text.isFieldEditor { return text }
            view = current.superview
        }
        return nil
    }

    func owns(_ editor: NSTextView) -> Bool {
        let view = control()
        return view === editor || (view as? NSTextField)?.currentEditor() === editor
    }

    func focus() -> NSTextView? {
        guard let window, let view = control(), !(view is NSSecureTextField) else { return nil }
        field = view as? NSTextField
        if let current = window.firstResponder as? NSTextView, owns(current) { return current }
        guard window.makeFirstResponder(view), let editor = window.firstResponder as? NSTextView,
              owns(editor) else { return nil }
        if field != nil || editor.selectedRange() == NSRange(location: 0, length: 0) {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        }
        return editor
    }

    func containsButton(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, button.window === window else { return false }
        return button.bounds.contains(button.convert(event.locationInWindow, from: nil))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, VoiceInput.shared.target === self { VoiceInput.shared.cancel() }
        super.viewWillMove(toWindow: newWindow)
    }
}

struct VoiceMarker: NSViewRepresentable {
    let view: VoiceMarkerView
    func makeNSView(context: Context) -> VoiceMarkerView { view }
    func updateNSView(_ view: VoiceMarkerView, context: Context) {}
}

private struct VoiceControl: ViewModifier {
    let alignment: Alignment
    @State private var anchor = VoiceAnchor()

    func body(content: Content) -> some View {
        content
            .background(VoiceMarker(view: anchor).allowsHitTesting(false))
            .padding(.trailing, 26)
            .overlay(alignment: alignment) { VoiceInputButton(anchor: anchor) }
    }
}

struct VoiceInputButton: View {
    let anchor: VoiceAnchor
    @Environment(\.isEnabled) private var enabled
    @State private var problem: String?
    private var input: VoiceInput { .shared }
    private var selected: Bool { input.target === anchor }
    private var recording: Bool { selected && input.phase == .recording }

    var body: some View {
        Button {
            if selected { input.toggle() }
            else { input.start(anchor, local: true) }
        } label: {
            Image(systemName: selected ? (recording ? "stop.circle.fill" : "hourglass") :
                    (problem == nil ? "mic.fill" : "exclamationmark.triangle.fill"))
                .font(.system(size: selected ? 15 : 12, weight: .medium))
                .foregroundStyle(selected ? Color.red : problem == nil ? Color.launcherAccent : Color.orange)
                .frame(width: 24, height: 22)
                .background(Color.launcherAccent.opacity(0.1), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .accessibilityLabel(selected ? (recording ? "停止语音输入" : "取消语音输入") : "语音输入")
        .help(problem ?? (selected ? (recording ? "停止并插入文字 · Esc 取消" : "处理中，点击取消") :
                          "语音输入 · 本机普通话，右键可选 Codex 联网转写"))
        .contextMenu {
            if selected { Button("取消语音输入") { input.cancel() } }
            else {
                Button("本机普通话") { input.start(anchor, local: true) }
                Button("用 Codex 联网转写…") {
                    do { try Privacy.check(.audio) }
                    catch { anchor.problem = error.localizedDescription; return }
                    let alert = NSAlert()
                    alert.messageText = "允许把本次录音发送给 Codex？"
                    alert.informativeText = "停止或录满 5 分钟后，录音将发送至 chatgpt.com。录音中按 Esc 可取消。"
                    alert.addButton(withTitle: "取消")
                    alert.addButton(withTitle: "允许本次并录音")
                    if alert.runModal() == .alertSecondButtonReturn { input.start(anchor, local: false) }
                }
            }
        }
        .background(VoiceMarker(view: anchor.button).allowsHitTesting(false))
        .onAppear { anchor.report = { problem = $0 } }
        .onDisappear { if selected { input.cancel() }; anchor.report = nil }
        .onChange(of: enabled) { if !enabled && selected { input.cancel() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notice in
            if selected, notice.object as? NSWindow === anchor.window, input.phase != .authorizing { input.cancel() }
        }
    }
}

extension View {
    func voiceInput(alignment: Alignment = .trailing) -> some View { modifier(VoiceControl(alignment: alignment)) }
}

struct VoiceTextField: View {
    let title: String
    @Binding var text: String
    let axis: Axis
    init(_ title: String, text: Binding<String>, axis: Axis = .horizontal) {
        self.title = title
        _text = text
        self.axis = axis
    }
    var body: some View { TextField(title, text: $text, axis: axis).voiceInput() }
}

struct VoiceTextEditor: View {
    @Binding var text: String
    var body: some View { TextEditor(text: $text).voiceInput(alignment: .topTrailing) }
}
