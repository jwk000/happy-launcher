import SwiftUI

struct FilesManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ToolNavigation(model: model, family: .files)
                Spacer()
                Menu("Finder 右键") {
                    Text("选中文件 → 右键 → 服务 → 复制文件路径")
                    Button("刷新系统服务") { NSUpdateDynamicServices(); model.notice = "已请求刷新。若菜单未显示，请在系统设置 → 键盘 → 键盘快捷键 → 服务中启用 HappyLauncher 的复制文件路径。" }
                    Button("打开键盘设置…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!) }
                }.fixedSize()
                Button("刷新", systemImage: "arrow.clockwise") { model.refreshFiles() }
            }.padding(24)
            Divider()
            switch model.filesPage {
            case .favorites: FavoritesLibraryView(model: model, store: store)
            case .compare: ComparisonEditorView(model: model, store: store)
            case .presets: ComparisonPresetsView(model: model, store: store)
            case .history: ComparisonHistoryView(model: model, store: store)
            }
        }
        .onAppear { model.refreshFiles() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshFiles() }
    }
}

private struct FavoritesLibraryView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var query = ""
    @State private var filter = "全部"
    @State private var selectedIDs = Set<String>()
    @State private var newURL = ""
    @State private var urlError = ""
    @State private var addingURL = false
    @State private var deleting = false
    @State private var dropTargeted = false
    private var selected: [Favorite] { store.data.favorites.filter { selectedIDs.contains($0.id) } }
    private var entries: [Favorite] {
        store.data.favorites.filter { (filter == "全部" || $0.kind.rawValue == filter) && (query.isEmpty || ($0.title + " " + $0.currentLocation).localizedStandardContains(query)) }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("文件、文件夹与网址").font(.headline)
                ListFilter("搜索名称或路径", text: $query)
                Picker("类型", selection: $filter) {
                    Text("全部").tag("全部")
                    ForEach(FileKind.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }.pickerStyle(.segmented)
                HStack {
                    Button("添加文件 / 文件夹…") { model.chooseFavorites() }
                    Button("网址…") { urlError = ""; addingURL = true }
                }.disabled(store.isReadOnly)
                List(selection: $selectedIDs) {
                    ForEach(entries) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.kind.icon).foregroundStyle(Color.launcherAccent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title).fontWeight(.medium).lineLimit(1)
                                Text(entry.currentLocation).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                                if entry.availabilityError != nil { Text("资源不可用 · 可重新定位").font(.caption2).foregroundStyle(.orange) }
                            }
                        }.padding(.vertical, 5).tag(entry.id)
                    }
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    if ids.count == 1, let entry = entries.first(where: { ids.contains($0.id) }) {
                        FavoriteContextActions(favorite: entry, model: model, store: store)
                    }
                } primaryAction: { ids in
                    if ids.count == 1, let entry = entries.first(where: { ids.contains($0.id) }),
                       entry.availabilityError == nil { model.open(entry) }
                }
                .overlay {
                    if entries.isEmpty {
                        Text(store.data.favorites.isEmpty ? "暂无收藏" : "没有匹配的收藏").foregroundStyle(.secondary)
                    }
                }
                Text("\(entries.count) 项 · 双击打开，可拖入文件或文件夹\n按住 ⌘ 选择两个对象进行比较")
                    .font(.caption).foregroundStyle(.secondary)
                if !selected.isEmpty && !selected.contains(where: \.isWeb) {
                    Button("加入批量文件 · \(selected.count) 项", systemImage: "square.stack.3d.up") {
                        model.addFavoritesToBatch(selected)
                    }.help("追加到批量列表，保留已有输入。执行前需预览。")
                }
            }.padding(20).frame(width: 320)
            Divider()
            if selected.count == 1, let item = selected.first {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Label(item.kind.rawValue, systemImage: item.kind.icon).font(.title).foregroundStyle(Color.launcherAccent)
                        VoiceTextField("收藏名称", text: Binding(get: { store.data.favorites.first { $0.id == item.id }?.title ?? "" }, set: { value in
                            store.update { data in if let i = data.favorites.firstIndex(where: { $0.id == item.id }) { data.favorites[i].title = value } }
                        })).font(.title2).textFieldStyle(.roundedBorder).disabled(store.isReadOnly)
                        Text(item.currentLocation).textSelection(.enabled).foregroundStyle(.secondary)
                        if let error = item.availabilityError { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                        HStack {
                            Button(item.kind == .folder ? "用 Finder 打开" : "打开", systemImage: "arrow.up.right") { model.open(item) }
                                .buttonStyle(LauncherActionStyle()).disabled(item.availabilityError != nil)
                            Button(item.isWeb ? "复制链接" : "复制路径") { model.copyLocation(item) }
                            ScreenPin(model, "favorite", item.id)
                        }
                        if !item.isWeb {
                            HStack {
                                Button("Finder 定位") { model.reveal(item) }.disabled(item.availabilityError != nil)
                                Button("复制 Shell 路径") { model.copyLocation(item, shell: true) }
                                Button("重新定位…") { model.chooseFavorites(replacing: item.id) }.disabled(store.isReadOnly)
                            }
                            Divider()
                            Text("Beyond Compare").font(.headline)
                            HStack {
                                Button("设为比较左侧") { model.chooseFavoriteSide(item, left: true) }
                                Button("设为比较右侧") { model.chooseFavoriteSide(item, left: false) }
                            }.disabled(item.availabilityError != nil)
                        }
                        Text("已贴到屏幕：\(store.data.cards.filter { $0.kind == "favorite" && $0.sourceID == item.id }.count) 处")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("重命名只修改收藏名称；取消收藏不会删除磁盘文件。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("取消收藏…", role: .destructive) { deleting = true }.disabled(store.isReadOnly)
                    }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if selected.count > 1 {
                VStack(spacing: 18) {
                    Text("已选择 \(selected.count) 项").font(.title2)
                    Text("选择两个同类型的本地对象，进入比较编辑页确认左右位置。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("比较选中的两项…") { model.compareFavorites(selected) }.disabled(selected.count != 2)
                }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("收藏常用位置", systemImage: "folder", description: Text("拖入文件或文件夹，或从左侧添加。\n收藏只记录位置，不移动或复制磁盘内容。"))
            }
        }
        .overlay { if dropTargeted { RoundedRectangle(cornerRadius: 10).stroke(Color.launcherAccent, lineWidth: 3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !store.isReadOnly else { return false }
            model.importFavorites(urls.filter(\.isFileURL)); return urls.contains(where: \.isFileURL)
        } isTargeted: { dropTargeted = $0 }
        .onAppear { if let id = model.favoriteID { selectedIDs = [id] } }
        .onChange(of: model.favoriteID) { _, id in
            if let id, !selectedIDs.contains(id) { filter = "全部"; query = ""; selectedIDs = [id] }
        }
        .onChange(of: selectedIDs) { _, ids in if ids.count == 1 { model.favoriteID = ids.first } }
        .onChange(of: filter) { _, _ in selectedIDs.formIntersection(Set(entries.map(\.id))) }
        .onChange(of: query) { _, _ in selectedIDs.formIntersection(Set(entries.map(\.id))) }
        .confirmationDialog("取消这个收藏？", isPresented: $deleting, titleVisibility: .visible) {
            Button("取消收藏", role: .destructive) {
                let ids = selectedIDs
                store.removeFavorites(ids)
                selectedIDs = []; model.favoriteID = nil
            }
        } message: { Text("不会删除磁盘文件。已有收藏卡片将显示收藏已移除，比较预设保留原路径。") }
        .sheet(isPresented: $addingURL) {
            VStack(alignment: .leading, spacing: 16) {
                Text("收藏网址").font(.title2.bold())
                VoiceTextField("https://example.com", text: $newURL).textFieldStyle(.roundedBorder)
                if !urlError.isEmpty { Text(urlError).foregroundStyle(.red) }
                HStack {
                    Button("取消") { addingURL = false }
                    Spacer()
                    Button("添加") {
                        do {
                            guard let url = URL(string: newURL.trimmingCharacters(in: .whitespacesAndNewlines)), !url.isFileURL else {
                                throw WorkspaceError.message("请输入有效的 http 或 https 网址。")
                            }
                            model.favoriteID = try store.addFavorite(url: url); newURL = ""; addingURL = false
                        } catch { urlError = error.localizedDescription }
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 460).launcherPresentation()
        }
    }
}

struct FavoriteContextActions: View {
    let favorite: Favorite
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var onStartScreen = false
    var body: some View {
        Button(favorite.kind == .folder ? "用 Finder 打开" : "打开") { model.open(favorite) }.disabled(favorite.availabilityError != nil)
        Button(favorite.isWeb ? "复制链接" : "复制路径") { model.copyLocation(favorite) }
        if !favorite.isWeb {
            Button("复制 Shell 转义路径") { model.copyLocation(favorite, shell: true) }
            Button("在 Finder 中定位") { model.reveal(favorite) }.disabled(favorite.availabilityError != nil)
            Divider()
            Button("设为比较左侧") { model.chooseFavoriteSide(favorite, left: true) }.disabled(favorite.availabilityError != nil)
            Button("设为比较右侧") { model.chooseFavoriteSide(favorite, left: false) }.disabled(favorite.availabilityError != nil)
        }
        Divider()
        if !onStartScreen {
            ScreenPin(model, "favorite", favorite.id, inMenu: true)
        }
        Button("在管理中心打开") { model.manage(.files, objectID: favorite.id) }
    }
}
