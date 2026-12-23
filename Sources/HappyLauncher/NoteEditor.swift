import AppKit
import SwiftUI

@MainActor
final class NoteTextView: NSTextView {
    private let documentUndoManager = UndoManager()
    override var undoManager: UndoManager? { documentUndoManager }
}

@MainActor
final class NoteEditorActions: ObservableObject {
    weak var textView: NSTextView?
    @Published var status = ""
    func format(compact: Bool) {
        guard let view = textView, !view.hasMarkedText() else { return }
        do {
            let replacement = try JSONDocument(view.string).formatted(compact: compact)
            guard replacement != view.string else { return }
            view.breakUndoCoalescing()
            let range = NSRange(location: 0, length: (view.string as NSString).length)
            guard view.shouldChangeText(in: range, replacementString: replacement) else { return }
            view.textStorage?.replaceCharacters(in: range, with: replacement)
            view.didChangeText()
            view.undoManager?.setActionName(compact ? "压缩 JSON" : "格式化 JSON")
        } catch { status = JSONDocument(view.string).status(in: view.string) }
    }
    func find() {
        let item = NSMenuItem(); item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView?.performFindPanelAction(item)
    }
}

struct NativeNoteEditor: NSViewRepresentable {
    @Binding var text: String
    var mode: NoteMode?
    var editable = true
    @ObservedObject var actions: NoteEditorActions

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        let view = NoteTextView()
        view.isRichText = false
        view.drawsBackground = false
        view.textColor = .labelColor
        view.insertionPointColor = .labelColor
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityLabel("便签正文")
        view.string = text
        view.delegate = context.coordinator
        // Off-key panels can undo without an NSTextView textDidChange notification.
        // Synchronize the document only if the delegate hasn't already done so.
        for event in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.undoChanged),
                                                   name: event, object: view.undoManager)
        }
        scroll.documentView = view
        actions.textView = view
        context.coordinator.refresh(view)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let changedMode = context.coordinator.parent.mode != mode
        context.coordinator.parent = self
        actions.textView = view
        view.isEditable = editable
        if view.string != text && !VoiceInput.shared.isPreviewing(view, source: text) {
            let selection = view.selectedRange()
            view.string = text
            // A second window changed this document; stale local undo must not overwrite newer content.
            view.undoManager?.removeAllActions()
            view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
            context.coordinator.refresh(view)
        } else if changedMode { context.coordinator.refresh(view) }
    }
    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) { coordinator.task?.cancel() }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeNoteEditor
        var task: Task<Void, Never>?
        init(_ parent: NativeNoteEditor) { self.parent = parent }
        @objc func undoChanged(_ notification: Notification) {
            guard let view = parent.actions.textView, view.string != parent.text else { return }
            parent.text = view.string
            refresh(view)
        }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            refresh(view)
        }
        func refresh(_ view: NSTextView) {
            task?.cancel()
            guard let mode = parent.mode else { return } // Clipboard snippets use the plain editor.
            let text = view.string
            task = Task { [weak self, weak view] in
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
                let analysis = await Task.detached(priority: .utility) { NoteHighlighting(text, mode: mode) }.value
                guard !Task.isCancelled, let self, let view, view.string == text, !view.hasMarkedText() else { return }
                let range = NSRange(location: 0, length: text.utf16.count)
                // Temporary drawing attributes leave characters, IME and the undo stack untouched.
                view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
                for span in analysis.spans {
                    let color: NSColor = switch span.style {
                    case .key: .systemPurple
                    case .string: .systemGreen
                    case .number: .systemOrange
                    case .literal: .systemBlue
                    case .comment: .secondaryLabelColor
                    }
                    view.layoutManager?.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span.range)
                }
                parent.actions.status = analysis.status
            }
        }
    }
}

struct NoteEditor: View {
    let id: String
    @ObservedObject var store: WorkspaceStore
    var compact = false
    var onEditorReady: ((NSTextView) -> Void)?
    var copy: ((String) -> Void)?
    var newNote: (() -> Void)?
    @StateObject private var actions = NoteEditorActions()
    @State private var voiceAnchor = VoiceAnchor()
    @State private var preview = false
    private var mode: NoteMode { note?.mode ?? .markdown }
    private var note: NoteDocument? { store.data.notes.first { $0.id == id } }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Picker("便签格式", selection: Binding(get: { mode }, set: { mode in
                    store.update { data in
                        if let i = data.notes.firstIndex(where: { $0.id == id }) { data.notes[i].mode = mode }
                    }
                })) {
                    ForEach(NoteMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().frame(width: compact ? 104 : 118)
                .onChange(of: mode) { preview = false }
                if mode == .markdown {
                    Button(preview ? "编辑" : "预览") { preview.toggle() }
                        .help(preview ? "返回 Markdown 源码" : "预览 Markdown，mermaid 代码块会显示为图表")
                }
                if mode == .json {
                    Button("格式化") { actions.format(compact: false) }
                    if !compact { Button("压缩") { actions.format(compact: true) } }
                }
                if compact {
                    if let copy { Button("复制") { copy(note?.text ?? "") } }
                    Menu {
                        Button("撤销") { actions.textView?.undoManager?.undo() }
                        Button("重做") { actions.textView?.undoManager?.redo() }
                        if mode == .json { Button("压缩 JSON") { actions.format(compact: true) } }
                        Button("查找 / 替换") { actions.find() }
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).frame(width: 25).disabled(preview)
                }
                if !compact && !preview {
                    Button("撤销") { actions.textView?.undoManager?.undo() }
                    Button("重做") { actions.textView?.undoManager?.redo() }
                    Button("查找 / 替换") { actions.find() }
                }
                Spacer(minLength: 0)
            }.controlSize(compact ? .small : .regular).disabled(store.isReadOnly)
            NativeNoteEditor(text: Binding(get: { note?.text ?? "" }, set: { text in
                store.update { data in
                    if let i = data.notes.firstIndex(where: { $0.id == id }) { data.notes[i].text = text }
                }
            }), mode: mode, editable: !store.isReadOnly && !preview, actions: actions)
                .background(VoiceMarker(view: voiceAnchor).allowsHitTesting(false))
                .disabled(store.isReadOnly || preview)
                .opacity(preview ? 0 : 1)
                .overlay {
                    if preview { MarkdownPreview(source: note?.text ?? "") }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .launcherCard(radius: 8)
                .onAppear {
                    guard let onEditorReady else { return }
                    // SwiftUI can call onAppear before the scroll view joins the window.
                    DispatchQueue.main.async {
                        if let view = actions.textView { onEditorReady(view) }
                    }
                }
            let voiceStatus = VoiceInput.shared.status(for: actions.textView)
            let status = Text(voiceStatus ?? actions.status).font(.caption2)
                .foregroundStyle(voiceStatus == nil ? Color.secondary : Color.launcherAccent)
                .lineLimit(compact ? 1 : 2, reservesSpace: !compact)
                .help(voiceStatus ?? actions.status).textSelection(.enabled)
            if newNote != nil { status }
            HStack(spacing: 8) {
                Group {
                    if newNote != nil {
                        Text(store.errorMessage.isEmpty ? store.saveStatus : store.errorMessage)
                            .lineLimit(1).help(store.errorMessage).font(.caption)
                    } else { status }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                VoiceInputButton(anchor: voiceAnchor)
                    .disabled(store.isReadOnly || preview)
                    .opacity(preview ? 0 : 1)
                Group {
                    if let newNote {
                        Button("新便签", systemImage: "plus", action: newNote).disabled(store.isReadOnly)
                    } else { Color.clear.frame(height: 0) }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            }.controlSize(.small)
        }
    }
}
