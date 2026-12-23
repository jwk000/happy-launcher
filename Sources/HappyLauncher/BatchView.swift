import SwiftUI

@MainActor
final class BatchController: ObservableObject {
    @Published private(set) var files: [URL] = []
    @Published var options = BatchOptions() { didSet { if oldValue != options { reset() } } }
    @Published private(set) var rows: [BatchItem] = []
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = ""
    @Published private(set) var undoCount = 0
    private var previous: [(BatchSource, URL)] = []
    private var cancelled = false
    private var planning: Task<[BatchItem],Error>?
    var runnable: Int { rows.filter(\.runnable).count }
    var failed: Int { rows.filter(\.failed).count }
    var blocked: Int { rows.filter(\.blocked).count }

    func reset() { rows = []; status = ""; progress = 0 }
    func use(_ rule: TextRule) {
        guard !busy else { return }
        options.mode = .text; options.text = rule
    }
    func add(_ urls: [URL]) {
        guard !busy else { return }
        reset()
        var seen = Set(files.map(\.path))
        var added = [URL]()
        var skipped = 0
        for url in urls where url.isFileURL {
            let value = try? url.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey,.isPackageKey])
            if value?.isSymbolicLink == true { skipped += 1; continue }
            if value?.isDirectory == true {
                guard value?.isPackage != true,
                      let children = try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:[.isRegularFileKey],options:.skipsHiddenFiles)
                else { skipped += 1; continue }
                added += children.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else { added.append(url) }
        }
        files += added.filter { seen.insert($0.standardizedFileURL.path).inserted }
        if skipped > 0 { status = "已跳过 \(skipped) 个链接、软件包或不可访问目录。" }
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { add(panel.urls) }
    }
    func destination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        if panel.runModal() == .OK { options.destination = panel.url }
    }
    func clear() { if !busy { files = []; reset() } }
    func remove(_ url: URL) { if !busy { files.removeAll { $0 == url }; reset() } }
    func move(_ index: Int, _ offset: Int) {
        guard !busy, files.indices.contains(index), files.indices.contains(index+offset) else { return }
        files.swapAt(index,index+offset); reset()
    }
    func cancel() {
        cancelled = true
        planning?.cancel()
        status = "正在停止，已完成的项目将保留…"
    }
    func preview() {
        guard !busy, !files.isEmpty else { return }
        reset(); cancelled = false; busy = true; status = "检查文件与目标路径…"
        let urls = files, settings = options
        let job = Task.detached(priority: .userInitiated) { try BatchEngine.plan(urls, options: settings) }
        planning = job
        Task {
            defer { busy = false; planning = nil }
            do {
                let result = try await job.value
                guard !cancelled else { status = "已停止"; return }
                rows = result
                status = settings.mode == .duplicates ? "检查完成 · \(rows.filter { $0.detail.hasPrefix("重复 ·") }.count) 个重复副本，未删除文件" :
                    "预览完成 · \(runnable) 项可执行 · \(blocked) 项跳过"
            } catch { status = cancelled ? "已停止" : error.localizedDescription }
        }
    }
    func run(onlyFailures: Bool = false) {
        guard !busy else { return }
        let targets = rows.indices.filter { rows[$0].runnable && (!onlyFailures || rows[$0].failed) }
        guard !targets.isEmpty else { return }
        let settings = options
        if settings.mode == .rename && !rows.contains(where: \.complete) { previous = []; undoCount = 0 }
        busy = true; cancelled = false; progress = 0
        Task {
            for (offset,i) in targets.enumerated() {
                if cancelled { break }
                let item = rows[i]
                status = "正在处理 \(offset+1) / \(targets.count) · \(item.original.lastPathComponent)"
                do {
                    let inverse = try await Task.detached(priority: .userInitiated) {
                        try await BatchEngine.execute(item, options: settings)
                    }.value
                    if let inverse {
                        previous.append((inverse,item.original)); undoCount = previous.count
                        if let index = files.firstIndex(of:item.original) { files[index] = inverse.url }
                    }
                    rows[i].complete = true; rows[i].failed = false; rows[i].detail = "完成"
                } catch { rows[i].failed = true; rows[i].detail = error.localizedDescription }
                progress = Double(offset+1)/Double(targets.count)
            }
            status = (cancelled ? "已停止" : "执行结束") + " · 完成 \(rows.filter(\.complete).count) · 失败 \(failed) · 跳过 \(blocked)"
            busy = false
        }
    }
    func undo() {
        guard !busy, !previous.isEmpty else { return }
        let list = previous
        busy = true; cancelled = false; progress = 0
        Task {
            var retained: [(BatchSource, URL)] = []
            var failures: [BatchItem] = []
            for (offset,pair) in list.enumerated() {
                let (source, url) = pair
                if cancelled { retained += list.dropFirst(offset); break }
                do {
                    try await Task.detached {
                        try source.validate()
                        try BatchEngine.exclusiveMove(source.url,to:url)
                    }.value
                    if let index = files.firstIndex(of:source.url) { files[index] = url }
                } catch {
                    retained.append(pair)
                    failures.append(BatchItem(inputs: [source], original: source.url, output: url, detail: error.localizedDescription,blocked: true))
                }
                progress = Double(offset+1)/Double(list.count)
            }
            rows = failures
            previous = retained; undoCount = retained.count
            status = "已还原 \(list.count-retained.count) 项，\(retained.count) 项尚未还原。"
            busy = false
        }
    }
}

struct BatchView: View {
    let model: LauncherModel
    @ObservedObject var batch: BatchController
    @State private var confirm = false
    @State private var retry = false
    @State private var undo = false
    @State private var hover = false
    private var mode: BatchMode { batch.options.mode }
    var body: some View {
        VStack(spacing: 15) {
            ToolsHeading(model: model, section: .batch, subtitle: "拖入文件或目录，目录仅取第一层普通文件。按列表顺序处理，目标重名时跳过。")
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Picker("操作",selection: $batch.options.mode) {
                        ForEach(BatchMode.allCases,id: \.self) { Text($0.rawValue) }
                    }.frame(width: 222)
                    Spacer()
                    Button("添加文件或目录…",systemImage: "plus") { batch.choose() }
                    Button("清空列表") { batch.clear() }
                }
                if mode.renameRule {
                    HStack {
                        VoiceTextField("前缀",text: $batch.options.prefix)
                        VoiceTextField("后缀",text: $batch.options.suffix)
                        Toggle("加序号",isOn: $batch.options.numbering)
                        if batch.options.numbering { Stepper("从 \(batch.options.start) 开始", value: $batch.options.start,in: 0...99999) }
                    }
                    HStack {
                        VoiceTextField("查找文件名（不含扩展名）",text: $batch.options.find)
                        VoiceTextField("替换为",text: $batch.options.replace)
                        Toggle("正则表达式",isOn: $batch.options.regex)
                    }
                }
                if mode == .image {
                    HStack {
                        Picker("格式",selection: $batch.options.jpeg) { Text("PNG").tag(false);Text("JPEG").tag(true) }.frame(width: 150)
                        Text("最长边")
                        TextField("像素", value: $batch.options.longest,format: .number).frame(width: 80)
                        Text("px · 0 保留尺寸，只缩小").foregroundStyle(.secondary)
                        if batch.options.jpeg {
                            Text("质量 \(Int(batch.options.quality*100))%")
                            Slider(value: $batch.options.quality,in: 0.1...1).frame(maxWidth: 130)
                        }
                    }
                }
                if mode == .text { TextRuleControls(rule: $batch.options.text,batch: true) }
                if mode != .rename && mode != .duplicates {
                    HStack {
                        Button("输出目录…",systemImage: "folder") { batch.destination() }
                        Text(batch.options.destination?.path ?? (mode.combined ? "首个文件所在目录" : "各源文件所在目录"))
                            .lineLimit(1).truncationMode(.middle)
                        if batch.options.destination != nil { Button("恢复默认") { batch.options.destination = nil } }
                        Spacer()
                        Text("保留原件").foregroundStyle(.secondary)
                    }
                }
            }.textFieldStyle(.roundedBorder).disabled(batch.busy).padding(15).launcherCard(radius: 14)
            HStack {
                Text("输入 · \(batch.files.count)").font(.headline)
                Menu("接力") {
                    Button("添加当前列表到接力盘") { model.handoff.addFiles(batch.files,source:"批量文件") }
                    Button("添加已完成的输出到接力盘") {
                        model.handoff.addFiles(batch.rows.filter(\.complete).compactMap(\.output),source:mode.rawValue)
                    }.disabled(!batch.rows.contains { $0.complete && $0.output != nil })
                }.fixedSize().disabled(batch.busy || batch.files.isEmpty)
                Spacer()
                if !batch.rows.isEmpty { Button("调整顺序与输入") { batch.reset() }.disabled(batch.busy) }
                if batch.undoCount > 0 { Button("撤销上次重命名 · \(batch.undoCount)") { undo = true }.disabled(batch.busy) }
            }
            listing.frame(maxWidth: .infinity,maxHeight: .infinity)
                .launcherCard(radius: 13)
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(hover ? Color.launcherAccent : .clear,lineWidth: 2))
                .dropDestination(for: URL.self) { urls,_ in
                    guard !batch.busy else { return false }
                    batch.add(urls); return true
                } isTargeted: { hover = $0 }
            if batch.busy { ProgressView(value: batch.progress) }
            HStack {
                Text(batch.status).lineLimit(2).help(batch.status).font(.callout)
                Spacer()
                if batch.busy { Button("停止") { batch.cancel() } }
                else {
                    Button(mode == .duplicates ? "开始检查" : "生成预览") { batch.preview() }.disabled(batch.files.isEmpty)
                    if batch.failed > 0 { Button("仅重试失败项") { retry = true; confirm = true } }
                    if mode != .duplicates {
                        Button("执行 \(batch.runnable) 项…") { retry = false; confirm = true }
                            .disabled(batch.runnable == 0).buttonStyle(LauncherActionStyle())
                    }
                }
            }
        }.padding(24)
        .confirmationDialog("确认\(mode.rawValue)？",isPresented: $confirm,titleVisibility: .visible) {
            Button("执行 \(retry ? batch.failed : batch.runnable) 项") { batch.run(onlyFailures: retry) }
        } message: {
            Text(mode == .rename ? "将按预览修改原文件名。本次会话内可撤销最近一批未被修改的文件。" : "将按预览创建新文件，不覆盖现有文件。")
        }
        .confirmationDialog("还原 \(batch.undoCount) 个文件的原名？",isPresented:$undo,titleVisibility:.visible) {
            Button("还原原名") { batch.undo() }
        } message: { Text("如原名已被占用或目标文件已发生变化，将跳过该项。") }
    }

    @ViewBuilder private var listing: some View {
        if batch.files.isEmpty {
            ContentUnavailableView("拖入一组文件", systemImage: "square.stack.3d.up",
                description: Text("支持改名、转码、文本转换、重复检查、清单、ZIP 和 PDF。"))
        } else {
            ScrollView {
                LazyVStack(alignment:.leading,spacing: 4) {
                    if batch.rows.isEmpty || mode.combined {
                        ForEach(Array(batch.files.enumerated()),id:\.element) { i,file in
                            HStack {
                                Text("\(i+1)").foregroundStyle(.secondary).monospacedDigit().frame(width: 42)
                                Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(file.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                Button { batch.move(i,-1) } label: { Image(systemName: "arrow.up") }.disabled(i==0)
                                Button { batch.move(i,1) } label: { Image(systemName: "arrow.down") }.disabled(i+1==batch.files.count)
                                Button { batch.remove(file) } label: { Image(systemName: "minus.circle") }
                            }.disabled(batch.busy).padding(.vertical,6)
                        }
                    }
                    ForEach(batch.rows) { item in
                        HStack {
                            Image(systemName: item.blocked || item.failed ? "exclamationmark.triangle" : item.complete ? "checkmark.circle.fill" : "arrow.right.circle")
                                .foregroundStyle(item.blocked || item.failed ? Color.orange : Color.launcherAccent)
                            VStack(alignment:.leading, spacing: 3) {
                                Text(item.original.path).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                                if let path = item.output { Text(path.path).lineLimit(1).truncationMode(.middle) }
                            }.help(item.original.path + "\n" + (item.output?.path ?? ""))
                            Spacer()
                            Text(item.detail).font(.callout).lineLimit(2).help(item.detail)
                            if item.complete || mode == .duplicates {
                                Button { NSWorkspace.shared.activateFileViewerSelecting([item.output ?? item.original]) } label: { Image(systemName: "magnifyingglass") }
                            }
                        }.padding(.vertical,6)
                        Divider()
                    }
                }.padding(12).buttonStyle(.borderless)
            }
        }
    }
}
