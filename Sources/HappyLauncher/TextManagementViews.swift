import SwiftUI

// Keep the list column anchored when the detail changes between a placeholder, editor and preview.
private struct TextManagementSplit<Sidebar: View, Detail: View>: View {
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 12, content: sidebar)
                .padding(20)
                .frame(width: 300, alignment: .topLeading)
                .frame(maxHeight: .infinity, alignment: .topLeading)
            Divider()
            ZStack { detail() }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .padding(24)
        }
    }
}

struct NotesManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var query = ""
    @State private var deleting = false
    @State private var focusNewNote: String?
    private var notes: [NoteDocument] {
        store.data.notes.filter { query.isEmpty || ($0.title + " " + $0.text).localizedStandardContains(query) }
    }
    private var note: NoteDocument? { store.data.notes.first { $0.id == model.noteID } }
    var body: some View {
        TextManagementSplit {
            LauncherHeading(title: "便签", icon: "note.text")
            Text("Markdown / JSON / YAML · 自动保存").font(.caption).foregroundStyle(.secondary)
            ListFilter("搜索标题或正文", text: $query)
            HStack {
                Text("\(notes.count) 份便签").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("新建便签", systemImage: "plus") {
                    query = ""
                    model.noteID = store.createNote()
                    focusNewNote = model.noteID
                }.buttonStyle(LauncherActionStyle()).disabled(store.isReadOnly)
            }
            ScrollViewReader { proxy in
                List(selection: $model.noteID) {
                    ForEach(notes) { note in
                        VStack(alignment: .leading, spacing: 5) {
                            Label(note.title.isEmpty ? "未命名" : note.title, systemImage: note.mode.icon).lineLimit(1)
                            Text(note.text.isEmpty ? "空白便签" : note.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }.padding(.vertical, 6).tag(note.id)
                    }
                }
                .onChange(of: notes.first?.id) { previous, first in
                    if let first, model.noteID == nil || model.noteID == previous || model.noteID == first {
                        proxy.scrollTo(first, anchor: .top)
                    }
                }.overlay {
                    if notes.isEmpty { Text(query.isEmpty ? "暂无便签" : "没有匹配的便签").foregroundStyle(.secondary) }
                }
            }
        } detail: {
            if let note {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VoiceTextField("标题", text: Binding(get: { self.note?.title ?? "" }, set: { title in
                            store.update { data in if let i = data.notes.firstIndex(where: { $0.id == note.id }) { data.notes[i].title = title } }
                        })).font(.title2.bold()).textFieldStyle(.plain)
                        Button("接力") { model.handoff.addText(note.text,source:note.title) }
                        Button("复制") { model.copy(self.note?.text ?? "") }
                        Button("悬浮", systemImage: "pip.enter") { model.desktop.show(.note(note.id)) }
                        ScreenPin(model, "note", note.id)
                    }
                    NoteEditor(id: note.id, store: store, onEditorReady: { editor in
                        guard focusNewNote == note.id, model.noteID == note.id else { return }
                        focusNewNote = nil
                        if let window = editor.window, window.isKeyWindow { window.makeFirstResponder(editor) }
                    }).id(note.id)
                    HStack {
                        Text("切换格式保留原文。⌘Z 撤销，⌘F 查找。").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("删除…", role: .destructive) { deleting = true }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).disabled(store.isReadOnly)
            } else {
                ContentUnavailableView("选择或创建便签", systemImage: "note.text", description: Text("在管理页完整编辑，在开始屏幕随手修改。"))
            }
        }
        .onChange(of: model.noteID) { _, id in
            if let id, !notes.contains(where: { $0.id == id }) { query = "" }
        }
        .confirmationDialog("删除这份便签？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除便签", role: .destructive) {
                store.update { $0.notes.removeAll { $0.id == model.noteID } }; model.noteID = nil
            }
        } message: { Text("关联卡片将显示内容已删除。删除不能撤销。") }
    }
}

struct ClipboardRecordingToggle: View {
    @ObservedObject var store: WorkspaceStore
    @VaultSetting(Privacy.mode) private var mode = false
    var body: some View {
        Toggle("自动记录剪贴板", isOn: Binding(
            get: { store.clipboardSettings.recording(privateMode: mode) },
            set: { store.setClipboardEnabled($0) }
        )).disabled(store.isReadOnly || mode)
        Text(mode ? "隐私模式已暂停自动记录" :
                !store.clipboardSettings.enabled ? "已暂停，仍可手动收纳" :
                store.clipboardSettings.collectImages == true ? "仅在本机记录文字和图片" : "仅在本机记录文字，图片需在策略中开启。")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct ClearClipboardHistory: View {
    @ObservedObject var store: WorkspaceStore
    let afterClear: () -> Void
    @State private var confirming = false
    var body: some View {
        let count = store.data.clips.filter { !$0.retained }.count
        Button("清空历史…", role: .destructive) { confirming = true }
            .disabled(store.isReadOnly || count == 0)
            .confirmationDialog("清空全部 \(count) 条历史记录？", isPresented: $confirming, titleVisibility: .visible) {
                Button("清空历史记录", role: .destructive) {
                    store.clearClipboardHistory()
                    store.flush()
                    afterClear()
                }
            } message: {
                Text("包括当前搜索结果之外的历史。保留片段、已固定卡片、便签和旧备份不受影响。清理不能撤销。")
            }
    }
}

struct ClipboardManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var query = ""
    @State private var retained = false
    @State private var deleting = false
    @State private var settings = false
    private var selected: ClipboardEntry? { store.data.clips.first { $0.id == model.clipID } }
    private var entries: [ClipboardEntry] {
        store.data.clips.filter { $0.retained == retained && (query.isEmpty || ($0.title + " " + $0.text + " " + ($0.sourceApp ?? "")).localizedStandardContains(query)) }
    }
    var body: some View {
        TextManagementSplit {
            LauncherHeading(title: "剪贴板", icon: "clipboard")
            ClipboardRecordingToggle(store: store)
            Picker("内容", selection: $retained) { Text("历史记录").tag(false); Text("保留片段").tag(true) }.pickerStyle(.segmented)
            ListFilter("搜索内容或来源", text: $query)
            HStack {
                Button("收纳当前内容") { query = ""; retained = false; model.clipID = store.captureClipboard() }
                    .buttonStyle(LauncherActionStyle())
                Button("策略…") { settings = true }
            }.disabled(store.isReadOnly)
            ScrollViewReader { proxy in
                List(selection: $model.clipID) {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            if let image = entry.image {
                                HStack {
                                    ClipboardPreview(image: image, store: store, maxPixels: 120).frame(width: 52, height: 40)
                                    Text(entry.title).fontWeight(.medium).lineLimit(2)
                                }
                            } else {
                                Text(entry.title).fontWeight(.medium).lineLimit(1)
                                if entry.text != entry.title {
                                    Text(entry.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            HStack {
                                Text(entry.sourceApp ?? (entry.automatic == true ? "来源未知" : "手动收纳"))
                                Spacer()
                                Text(entry.createdAt, style: .time)
                            }.font(.caption2).foregroundStyle(.secondary)
                        }.padding(.vertical, 5).tag(entry.id)
                    }
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if let entry = entries.first(where: { ids.contains($0.id) }) {
                        Button("复制", systemImage: "doc.on.doc") { model.copy(entry) }
                    }
                } primaryAction: { ids in
                    if let entry = entries.first(where: { ids.contains($0.id) }) { model.copy(entry) }
                }
                .help("双击记录或选中后按回车复制")
                .onChange(of: entries.first?.id) { previous, first in
                    if let first, model.clipID == nil || model.clipID == previous || model.clipID == first {
                        proxy.scrollTo(first, anchor: .top)
                    }
                }.overlay { if entries.isEmpty { Text(query.isEmpty ? "暂无记录" : "没有匹配的记录").foregroundStyle(.secondary) } }
            }
            Text(retained ? "\(entries.count) 条保留片段 · 不自动清理" : "\(entries.count) 条 · 历史保留 24 小时 / 最多 \(store.clipboardSettings.countLimit) 条")
                .font(.caption).foregroundStyle(.secondary)
            ScreenPin(model, "clipboard-history", "history", title: "贴历史面板到屏幕")
            ClearClipboardHistory(store: store) { if !retained { model.clipID = nil } }
        } detail: {
            if let entry = selected {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        if entry.retained {
                            VoiceTextField("片段名称", text: Binding(get: { selected?.title ?? "" }, set: { store.editRetainedClip(entry.id, title: $0) }))
                                .font(.title2.bold()).textFieldStyle(.plain).disabled(store.isReadOnly)
                        } else { Text(entry.title).font(.title2.bold()).lineLimit(1) }
                        Spacer()
                        Button("接力") {
                            do { model.handoff.receive([try model.handoff.clip(entry)]) }
                            catch { model.notice = error.localizedDescription }
                        }
                        Button("复制") { model.copy(entry) }.buttonStyle(LauncherActionStyle())
                        if entry.retained {
                            ScreenPin(model, "clip", entry.id)
                        } else {
                            Button("贴到屏幕…", systemImage: "pin") { model.pinOrReveal(kind: "clip", sourceID: entry.id) }
                                .disabled(store.isReadOnly)
                        }
                    }
                    HStack {
                        Label(entry.retained ? "长期保留" : "历史记录", systemImage: entry.retained ? "pin.fill" : "clock")
                        Text(entry.createdAt.formatted(date: .abbreviated, time: .standard))
                        Text(entry.sourceApp ?? (entry.automatic == true ? "来源未知" : "手动收纳"))
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack {
                        if !entry.retained {
                            Button("保留此片段") {
                                if let id = store.retainClip(entry.id) { retained = true; model.clipID = id }
                            }
                        }
                        if entry.image == nil {
                            Button("文本工具") { model.textTools.receive(entry.text); model.manage(.textTools) }
                            Button("转为便签并编辑") {
                                let note = NoteDocument(title: entry.title, text: entry.text)
                                store.update { $0.notes.insert(note, at: 0) }; model.manage(.notes, objectID: note.id)
                            }
                        }
                    }.disabled(store.isReadOnly)
                    ZStack {
                        if let image = entry.image {
                            VStack {
                                ClipboardPreview(image: image, store: store, maxPixels: 2048).padding(12)
                                Button("打开图片工具 · 贴图 / OCR") {
                                    if let bytes = store.clipboardImageData(image) {
                                        model.studio.ingest(bytes); model.manage(.shots)
                                    }
                                }
                            }
                        } else if entry.retained {
                            RetainedClipEditor(id: entry.id, store: store).id(entry.id)
                        } else {
                            ScrollView {
                                Text(entry.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(14)
                            }.id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .launcherCard(radius: 10)
                    HStack {
                        Text(entry.image != nil ? "图片仅保存在本机。复制可粘贴原图。" :
                             (entry.retained ? "编辑片段会更新卡片，历史原文保持不变。" : "可转为便签编辑，贴到屏幕时会自动保留。"))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("删除…", role: .destructive) { deleting = true }.disabled(store.isReadOnly)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView("选择一条记录", systemImage: "clipboard", description: Text("可自动记录文字和图片，跳过文件和文件夹。\n保留片段不受历史清理影响。"))
            }
        }
        .onAppear { if let selected { retained = selected.retained } }
        .onChange(of: model.clipID) { _, _ in
            if let selected {
                if !entries.contains(where: { $0.id == selected.id }) { query = "" }
                retained = selected.retained
            }
        }
        .onChange(of: retained) { _, _ in if selected?.retained != retained { model.clipID = nil } }
        .sheet(isPresented: $settings) { ClipboardPolicyView(store: store).launcherPresentation() }
        .confirmationDialog("删除这条记录？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除记录", role: .destructive) { store.update { $0.clips.removeAll { $0.id == model.clipID } }; model.clipID = nil }
        } message: { Text("删除不能撤销；关联卡片会显示内容已删除。") }
    }
}

struct ClipboardPolicyView: View {
    @VaultSetting(Privacy.mode) private var mode = false
    @ObservedObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ClipboardSettings()
    @State private var confirming = false
    private var removals: Int { store.cleanupCandidates(settings: draft).count }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("剪贴板保留与采集策略").font(.title2.bold())
            Toggle("自动记录时包含图片（无法识别图片内的敏感文字）",
                   isOn: Binding(get: { draft.collectImages == true }, set: { draft.collectImages = $0 }))
            if mode || !store.clipboardSettings.enabled {
                Text("当前已暂停采集。此偏好仅在重新开启自动记录后生效。").foregroundStyle(.secondary)
            }
            Stepper("最多 \(draft.maximumCount) 条历史", value: $draft.maximumCount, in: 10...1000, step: 10)
            Text("文字和图片历史仅保留 24 小时，手动保留的片段不受影响。").foregroundStyle(.secondary)
            Text("排除应用的 Bundle ID（每行一个）").font(.headline)
            VoiceTextEditor(text: $draft.excludedBundleIDs).font(.system(.body, design: .monospaced)).frame(height: 110).padding(6).launcherCard(radius: 8)
                .border(Color.secondary.opacity(0.3))
            Text("过滤疑似凭据，记录文字（最多 64 KB）和可选图片（最多 64 MB、6400 万像素），跳过文件和文件夹。忽略私密、临时、自动生成标记和本工具复制按钮产生的内容。来源按前台应用判断，处理敏感内容时建议暂停。")
                .font(.caption).foregroundStyle(.secondary)
            Text("应用后将清理 \(removals) 条历史，保留片段不受影响。").font(.callout)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("应用策略") { if removals > 0 { confirming = true } else { apply() } }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 510)
        .onAppear { draft = store.clipboardSettings }
        .confirmationDialog("应用策略并清理 \(removals) 条历史？", isPresented: $confirming, titleVisibility: .visible) {
            Button("应用并清理", role: .destructive) { apply() }
        } message: { Text("清理不能撤销，请先保留仍需使用的内容。") }
    }
    private func apply() {
        draft.enabled = store.clipboardSettings.enabled
        store.update { $0.clipboardSettings = draft }; store.cleanupClipboard(); dismiss()
    }
}

struct ClipboardHistoryCard: View {
    @VaultSetting(Privacy.mode) private var mode = false
    let size: CardSize
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(mode ? "隐私模式已暂停采集" : store.clipboardSettings.enabled ? (store.clipboardSettings.collectImages == true ? "正在记录文字和图片" : "正在记录文字") : "采集已暂停").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(mode ? "已暂停" : store.clipboardSettings.enabled ? "暂停" : "开启") { store.setClipboardEnabled(!store.clipboardSettings.enabled) }
                    .disabled(store.isReadOnly || mode)
            }
            let entries = store.data.clips.filter { !$0.retained }
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if entries.isEmpty {
                        Text("复制的文字和图片会出现在这里").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(entries) { entry in
                        HStack {
                            if let image = entry.image {
                                ClipboardPreview(image: image, store: store, maxPixels: 72).frame(width: 32, height: 28)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.image == nil ? entry.text : entry.title).font(.caption).lineLimit(1)
                                Text(entry.createdAt, style: .time).font(.caption2).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Button { model.copy(entry) } label: { Image(systemName: "doc.on.doc") }.help("复制这条记录")
                            Button { _ = store.retainClip(entry.id); model.notice = "已保留片段" } label: { Image(systemName: "pin") }
                                .help("保留这条记录").disabled(store.isReadOnly)
                        }
                    }
                }
                .padding(.trailing, 10)
                .padding(.vertical, 2)
            }
            .accessibilityLabel("剪贴板历史记录")
            if size.showsDetails { Button("全部历史与清理…") { model.manage(.clipboard) } }
        }.controlSize(.small)
    }
}

struct RetainedClipEditor: View {
    let id: String
    @ObservedObject var store: WorkspaceStore
    @StateObject private var actions = NoteEditorActions()
    var body: some View {
        NativeNoteEditor(text: Binding(get: { store.data.clips.first { $0.id == id }?.text ?? "" },
                                       set: { store.editRetainedClip(id, text: $0) }),
                         mode: nil, editable: !store.isReadOnly, actions: actions)
            .voiceInput(alignment: .topTrailing).disabled(store.isReadOnly)
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct ClipboardPreview: View {
    let image: ClipboardImage
    let store: WorkspaceStore
    let maxPixels: Int
    @State private var preview: CGImage?

    var body: some View {
        Color.clear.overlay {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: image.id) {
            preview = nil
            guard let bytes = store.clipboardImageData(image) else { return }
            let result = await Task.detached(priority: .userInitiated) { [maxPixels] in
                ClipboardImage.preview(bytes, maxPixels: maxPixels)
            }.value
            if !Task.isCancelled { preview = result }
        }
    }
}
