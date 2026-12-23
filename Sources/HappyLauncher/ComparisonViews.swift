import SwiftUI

struct ComparisonEditorView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    private var validation: String? {
        do { _ = try BeyondCompare.validate(model.comparisonDraft.preset(), favorites: store.data.favorites); return nil }
        catch { return error.localizedDescription }
    }
    private var tool: URL? { try? model.beyondCompareApplication() }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text(model.comparisonDraft.editingID == nil ? "新建比较 / 合并" : "编辑比较 / 合并预设").font(.title2.bold())
                    Spacer()
                    Button("新建空白任务") { model.comparisonDraft = ComparisonDraft() }
                }
                VoiceTextField("预设名称（不填时使用左右文件名）", text: $model.comparisonDraft.title).textFieldStyle(.roundedBorder)
                Picker("比较模式", selection: $model.comparisonDraft.mode) {
                    ForEach(CompareMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).frame(maxWidth: 480)
                HStack(alignment: .top, spacing: 16) {
                    ComparisonSideView(left: true, model: model, store: store)
                    ComparisonSideView(left: false, model: model, store: store)
                }
                if model.comparisonDraft.mode == .merge {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("祖先文件（可选）").font(.headline)
                        Text(model.comparisonDraft.ancestor?.location ?? "不指定时进行二方合并")
                            .font(.caption.monospaced()).textSelection(.enabled)
                        HStack {
                            Button("选择祖先…") { model.chooseMergeAncestor() }
                            Button("移除祖先") { model.comparisonDraft.ancestor = nil }.disabled(model.comparisonDraft.ancestor == nil)
                        }
                        Divider()
                        Text("独立输出文件").font(.headline)
                        Text(model.comparisonDraft.outputPath ?? "请选择输出位置")
                            .font(.caption.monospaced()).textSelection(.enabled)
                        HStack {
                            Button("选择输出…") { model.chooseMergeOutput() }
                            if let path = model.comparisonDraft.outputPath {
                                Button("复制输出路径") { model.copy(path) }
                            }
                        }
                        Text("输入只读，输出可编辑。启动前会再次确认；输入文件和祖先文件不能作为输出。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                        .launcherCard(radius: 12)
                }
                HStack {
                    Button("交换两侧", systemImage: "arrow.left.arrow.right") {
                        let left = model.comparisonDraft.left
                        model.comparisonDraft.left = model.comparisonDraft.right; model.comparisonDraft.right = left
                    }
                    Spacer()
                    Button("保存预设") { _ = model.saveComparisonDraft() }.disabled(validation != nil || store.isReadOnly)
                    Button("保存并贴到屏幕") {
                        if let id = model.saveComparisonDraft() { model.requestPin(kind: "comparison", id: id) }
                    }.disabled(validation != nil || store.isReadOnly)
                    Button(model.comparisonDraft.mode == .merge ? "启动合并…" : "开始比较", systemImage: "arrow.left.arrow.right") { model.launchComparisonDraft() }
                        .buttonStyle(LauncherActionStyle()).disabled(validation != nil || tool == nil || store.isReadOnly)
                }
                if let validation { Label(validation, systemImage: "info.circle").font(.callout).foregroundStyle(.orange) }
                Divider()
                Text("Beyond Compare").font(.headline)
                Text(tool?.path ?? "未找到 Beyond Compare，请安装后选择应用位置。")
                    .font(.caption).foregroundStyle(tool == nil ? .orange : .secondary).textSelection(.enabled)
                HStack {
                    Button("选择应用…") { model.chooseBeyondCompare() }.disabled(store.isReadOnly)
                    Button("自动检测") { store.update { $0.beyondCompareAppPath = nil }; model.refreshFiles() }.disabled(store.isReadOnly)
                }
                Text("文件与目录比较以只读方式打开。文件合并使用 Text Merge（需要 Beyond Compare Pro 或有效试用），在外部工具中检查冲突并保存；启动记录不代表已保存结果。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(24)
        }
    }
}

private struct ComparisonSideView: View {
    let left: Bool
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    private var resource: FileReference? { left ? model.comparisonDraft.left : model.comparisonDraft.right }
    private var resolved: URL? { try? resource?.resolvedURL(favorites: store.data.favorites) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(left ? "左侧" : "右侧").font(.headline)
            Image(systemName: model.comparisonDraft.mode.kind.icon).font(.title).foregroundStyle(Color.launcherAccent)
            Text(resource?.name ?? "尚未选择").font(.headline).lineLimit(2)
            Text(resolved?.path ?? resource?.location ?? "拖入对象，或从本机 / 收藏中选择")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Button("选择…") { model.chooseComparisonSide(left: left) }
                Menu("从收藏选择") {
                    let favorites = store.data.favorites.filter { !$0.isWeb && $0.kind == model.comparisonDraft.mode.kind }
                    if favorites.isEmpty { Text("暂无同类型收藏") }
                    ForEach(favorites) { favorite in
                        Button(favorite.title) { model.chooseFavoriteSide(favorite, left: left) }.disabled(favorite.availabilityError != nil)
                    }
                }
            }
            if let resource {
                HStack {
                    Button("复制路径") { model.copy(resolved?.path ?? resource.location) }
                    Button("Finder 定位") { if let resolved { NSWorkspace.shared.activateFileViewerSelecting([resolved]) } }.disabled(resolved == nil)
                    Button("移除") { if left { model.comparisonDraft.left = nil } else { model.comparisonDraft.right = nil } }
                }.controlSize(.small)
            }
        }.padding(18).frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .launcherCard(radius: 12)
            .dropDestination(for: URL.self) { urls, _ in
                guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                model.setComparisonSide(url, left: left); return true
            }
    }
}

struct ComparisonPresetsView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var query = ""
    @State private var deleting = false
    private var selected: ComparisonPreset? { store.comparisonPresets.first { $0.id == model.comparisonID } }
    private var matches: [ComparisonPreset] {
        store.comparisonPresets.filter { query.isEmpty || $0.searchText.localizedStandardContains(query) }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("比较与合并预设").font(.headline)
                ListFilter("搜索名称或路径", text: $query)
                Button("新建比较 / 合并") { model.comparisonDraft = ComparisonDraft(); model.filesPage = .compare }
                List(selection: $model.comparisonID) {
                    ForEach(matches) { preset in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(preset.title).fontWeight(.medium).lineLimit(1)
                            Text(preset.mode.rawValue + " · " + preset.left.name + " ↔ " + preset.right.name)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }.padding(.vertical, 6).tag(preset.id)
                    }
                }
            }.padding(20).frame(width: 290)
            Divider()
            if let selected {
                VStack(alignment: .leading, spacing: 20) {
                    Text(selected.title).font(.title2.bold())
                    ComparisonSummary(preset: selected, store: store)
                    HStack {
                        Button(selected.mode == .merge ? "启动合并…" : "开始比较") { model.launchComparison(selected) }.buttonStyle(LauncherActionStyle()).disabled(store.isReadOnly)
                        Button("编辑预设…") { model.editComparison(selected) }
                        ScreenPin(model, "comparison", selected.id)
                    }
                    Button(selected.mode == .merge ? "临时调整后合并…" : "临时调整后比较…") { model.editComparison(selected, asCopy: true) }
                    Text("临时调整不会改变原预设。保存到新预设后，可单独固定为卡片。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("删除预设…", role: .destructive) { deleting = true }.disabled(store.isReadOnly)
                }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
            } else { ContentUnavailableView("选择比较预设", systemImage: "arrow.left.arrow.right", description: Text("保存常用文件对或目录对，下次一键启动。")) }
        }
        .onChange(of: model.comparisonID) { _, id in
            if let id, !matches.contains(where: { $0.id == id }) { query = "" }
        }
        .confirmationDialog("删除比较预设？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除预设", role: .destructive) {
                store.update { $0.comparisonPresets?.removeAll { $0.id == model.comparisonID } }; model.comparisonID = nil
            }
        } message: { Text("不会删除磁盘文件和历史记录。关联卡片将显示预设已删除。") }
    }
}

struct ComparisonHistoryView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var selection: String?
    @State private var query = ""
    @State private var clearing = false
    @State private var deleting = false
    private var selected: ComparisonHistory? { store.comparisonHistory.first { $0.id == selection } }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("比较与合并历史").font(.headline)
                ListFilter("搜索名称或路径", text: $query)
                List(selection: $selection) {
                    ForEach(store.comparisonHistory.filter { query.isEmpty || $0.comparison.searchText.localizedStandardContains(query) }) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.comparison.title).fontWeight(.medium).lineLimit(1)
                            Text(item.status + " · " + item.comparison.mode.rawValue).font(.caption).foregroundStyle(item.status == "已启动" ? Color.secondary : Color.orange)
                            Text(item.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
                        }.padding(.vertical, 5).tag(item.id)
                    }
                }
                Text("保留最近 200 次启动记录，不保存文件内容快照。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("清空历史…", role: .destructive) { clearing = true }.disabled(store.comparisonHistory.isEmpty || store.isReadOnly)
            }.padding(20).frame(width: 290)
            Divider()
            if let selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(selected.comparison.title).font(.title2.bold())
                        Text(selected.status).font(.headline)
                        Text(selected.message).foregroundStyle(.secondary).textSelection(.enabled)
                        ComparisonSummary(preset: selected.comparison, store: store)
                        Button(selected.comparison.mode == .merge ? "重新合并当前文件…" : "重新比较当前文件") { model.launchComparison(selected.comparison) }.disabled(store.isReadOnly)
                        Button("从记录创建预设…") { model.editComparison(selected.comparison, asCopy: true) }
                        Button("保存为预设并贴到屏幕") {
                            var preset = selected.comparison; preset.id = UUID().uuidString
                            do {
                                let id = try store.saveComparison(preset); model.requestPin(kind: "comparison", id: id)
                            } catch { model.notice = error.localizedDescription }
                        }.disabled(store.isReadOnly)
                        Text("重开任务读取当前文件内容，不还原历史版本。清空历史不会删除预设或其卡片。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("删除这条记录…", role: .destructive) { deleting = true }.disabled(store.isReadOnly)
                    }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { ContentUnavailableView("暂无选中的记录", systemImage: "clock", description: Text("比较启动后在这里查看时间、两侧路径和启动状态。")) }
        }
        .confirmationDialog("清空全部 \(store.comparisonHistory.count) 条比较历史？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { store.clearComparisonHistory(); selection = nil }
        } message: { Text("只清除启动记录，不删除文件、预设或卡片。清理不能撤销。") }
        .confirmationDialog("删除这条启动记录？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除记录", role: .destructive) { store.update { $0.comparisonHistory?.removeAll { $0.id == selection } }; selection = nil }
        }
    }
}

private struct ComparisonSummary: View {
    let preset: ComparisonPreset
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(preset.mode.rawValue + (preset.mode == .merge ? " · 输入只读 / 输出可编辑" : " · Beyond Compare · 只读")).font(.callout)
            ForEach([true, false], id: \.self) { left in
                let reference = left ? preset.left : preset.right
                Text((left ? "左侧：" : "右侧：") + ((try? reference.resolvedURL(favorites: store.data.favorites).path) ?? reference.location))
                    .font(.callout.monospaced()).textSelection(.enabled)
            }
            if preset.mode == .merge {
                Text("祖先：" + (preset.ancestor?.location ?? "未指定"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text("输出：" + (preset.outputPath ?? "未指定"))
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            if let path = preset.outputPath, preset.mode == .merge {
                Button("Finder 定位输出") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    .disabled(!FileManager.default.fileExists(atPath: path))
            }
            if let error = comparisonError(preset, store: store) {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

@MainActor
func comparisonError(_ preset: ComparisonPreset, store: WorkspaceStore) -> String? {
    do { _ = try BeyondCompare.validate(preset, favorites: store.data.favorites); return nil }
    catch { return error.localizedDescription }
}

struct ComparisonCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        if let preset = store.comparisonPresets.first(where: { $0.id == card.sourceID }) {
            Text(preset.mode.rawValue + (preset.mode == .merge ? " · 确认后启动" : " · 只读")).font(.caption).foregroundStyle(.secondary)
            Text(preset.left.name + " ↔ " + preset.right.name).font(.caption).lineLimit(card.size.showsDetails ? 3 : 1)
            if let error = comparisonError(preset, store: store) {
                Text(error).font(.caption2).foregroundStyle(.orange).lineLimit(2)
            }
            if preset.mode == .merge {
                Text("输出 → " + (preset.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未指定"))
                    .font(.caption).lineLimit(1).help(preset.outputPath ?? "")
                if card.size.showsDetails { Text("祖先：" + (preset.ancestor?.name ?? "未指定（二方合并）")).font(.caption2).lineLimit(1) }
            }
            Spacer(minLength: 0)
            HStack {
                Button(preset.mode == .merge ? "启动合并…" : "开始比较") { model.launchComparison(preset) }.disabled(store.isReadOnly)
                Button(preset.mode == .merge ? "交换后合并…" : "交换后比较") {
                    var temporary = preset; temporary.left = preset.right; temporary.right = preset.left
                    model.launchComparison(temporary)
                }.disabled(store.isReadOnly)
                Menu {
                    Button("临时替换对象…") { model.editComparison(preset, asCopy: true) }
                    Button("编辑预设…") { model.editComparison(preset) }
                    if let path = preset.outputPath, preset.mode == .merge {
                        Button("复制输出路径") { model.copy(path) }
                        Button("Finder 定位输出") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                            .disabled(!FileManager.default.fileExists(atPath: path))
                    }
                } label: { Image(systemName: "slider.horizontal.3") }.menuStyle(.borderlessButton).frame(width: 24).help("比较操作")
            }.controlSize(.small)
        } else { MissingCardView() }
    }
}
