import AppKit
import UniformTypeIdentifiers

struct ComparisonDraft {
    var editingID: String?
    var title = ""
    var mode = CompareMode.files
    var left: FileReference?
    var right: FileReference?
    var ancestor: FileReference?
    var outputPath: String?
    func preset() throws -> ComparisonPreset {
        guard let left, let right else { throw WorkspaceError.message("请先选择左侧和右侧对象。") }
        return ComparisonPreset(id: editingID ?? UUID().uuidString,
                                title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "\(left.name) ↔ \(right.name)" : title,
                                mode: mode, left: left, right: right, ancestor: mode == .merge ? ancestor : nil, outputPath: mode == .merge ? outputPath : nil)
    }
}

@MainActor
extension LauncherModel {
    func reveal(_ favorite: Favorite) {
        do {
            let url = try favorite.resolvedURL()
            guard url.isFileURL else { return }
            if startVisible { dismissStart?() }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { notice = error.localizedDescription }
    }
    func copyLocation(_ favorite: Favorite, shell: Bool = false) {
        let path = favorite.currentLocation
        copy(shell && !favorite.isWeb ? BeyondCompare.shellQuoted(path) : path)
        if favorite.availabilityError != nil { notice = "已复制保存的路径；当前资源不可用。" }
    }
    func refreshFiles() {
        store.refreshFavorites()
        fileRefreshToken = UUID()
    }
    func importFavorites(_ urls: [URL]) {
        guard !store.isReadOnly else { return }
        var errors: [String] = []
        for url in urls {
            do { favoriteID = try store.addFavorite(url: url) }
            catch { errors.append("\(url.lastPathComponent)：\(error.localizedDescription)") }
        }
        if !errors.isEmpty { notice = errors.joined(separator: "\n") }
        refreshFiles()
    }
    func addFavoritesToBatch(_ favorites: [Favorite]) {
        guard !favorites.isEmpty, !favorites.contains(where: \.isWeb) else {
            notice = "批量处理只接受本地文件和文件夹。"; return
        }
        guard !batch.busy else { notice = "请等待当前批量任务完成。"; return }
        do {
            let urls = try favorites.map { try $0.resolvedURL() }
            batch.add(urls)
            section = .batch
        } catch { notice = error.localizedDescription }
    }

    func chooseFavoriteSide(_ favorite: Favorite, left: Bool) {
        do {
            let reference = try FileReference(favorite: favorite)
            if comparisonDraft.left == nil && comparisonDraft.right == nil && comparisonDraft.mode != .merge {
                comparisonDraft.mode = favorite.kind == .folder ? .folders : .files
            }
            if left { comparisonDraft.left = reference } else { comparisonDraft.right = reference }
            filesPage = .compare
            manage(.files)
        } catch { notice = error.localizedDescription }
    }
    func compareFavorites(_ values: [Favorite]) {
        guard values.count == 2 else { notice = "请选择两个文件或两个文件夹。"; return }
        do {
            guard values[0].kind == values[1].kind, !values.contains(where: \.isWeb) else {
                throw WorkspaceError.message("请选择两个文件或两个文件夹，不能混选或比较网址。")
            }
            comparisonDraft = ComparisonDraft(mode: values[0].kind == .folder ? .folders : .files,
                                              left: try FileReference(favorite: values[0]), right: try FileReference(favorite: values[1]))
            filesPage = .compare
        } catch { notice = error.localizedDescription }
    }
    func chooseComparisonSide(left: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = comparisonDraft.mode != .folders
        panel.canChooseDirectories = comparisonDraft.mode == .folders
        panel.allowsMultipleSelection = false
        panel.prompt = left ? "选择左侧" : "选择右侧"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            setComparisonSide(url, left: left)
        }
    }
    func setComparisonSide(_ url: URL, left: Bool) {
        do {
            let resource = try FileReference(url: url)
            if left { comparisonDraft.left = resource } else { comparisonDraft.right = resource }
        } catch { notice = error.localizedDescription }
    }
    func chooseMergeAncestor() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do { comparisonDraft.ancestor = try FileReference(url: url) }
            catch { notice = error.localizedDescription }
        }
    }
    func chooseMergeOutput() {
        let panel = NSSavePanel()
        panel.title = "选择合并输出位置"; panel.prompt = "选择输出"
        panel.nameFieldStringValue = comparisonDraft.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "merged.txt"
        if let path = comparisonDraft.outputPath { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            comparisonDraft.outputPath = url.path
        }
    }
    func editComparison(_ preset: ComparisonPreset, asCopy: Bool = false) {
        comparisonDraft = ComparisonDraft(editingID: asCopy ? nil : preset.id, title: preset.title,
                                          mode: preset.mode, left: preset.left, right: preset.right, ancestor: preset.ancestor, outputPath: preset.outputPath)
        filesPage = .compare
        manage(.files)
    }
    @discardableResult func saveComparisonDraft() -> String? {
        do {
            let preset = try comparisonDraft.preset()
            let id = try store.saveComparison(preset)
            comparisonDraft.editingID = id
            comparisonID = id
            notice = "比较预设已保存"
            return id
        } catch { notice = error.localizedDescription; return nil }
    }
    func beyondCompareApplication() throws -> URL {
        if let path = store.data.beyondCompareAppPath, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            _ = try BeyondCompare.executable(in: url)
            return url
        }
        let candidates = [URL(fileURLWithPath: "/Applications/Beyond Compare.app"),
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Beyond Compare.app")]
        for url in candidates where (try? BeyondCompare.executable(in: url)) != nil { return url }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BeyondCompare.bundleID),
           (try? BeyondCompare.executable(in: url)) != nil { return url }
        throw WorkspaceError.message("未找到 Beyond Compare，请安装后选择应用位置。")
    }
    func chooseBeyondCompare() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.canChooseFiles = true
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = "选择 Beyond Compare"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            do {
                _ = try BeyondCompare.executable(in: url)
                store.update { $0.beyondCompareAppPath = url.path }
            } catch { notice = error.localizedDescription }
        }
    }
    func launchComparison(_ preset: ComparisonPreset) {
        guard !confirmingMerge else { return }
        guard !store.isReadOnly else { notice = "工作空间为只读，无法记录比较历史。"; return }
        var history = ComparisonHistory(comparison: preset, status: "启动失败", message: "")
        do {
            var invocation = try BeyondCompare.invocation(preset, favorites: store.data.favorites, app: beyondCompareApplication())
            if let output = invocation.output {
                let alert = NSAlert()
                alert.messageText = FileManager.default.fileExists(atPath: output.path) ? "合并输出文件已存在" : "启动文件合并？"
                alert.informativeText = "左侧：\(invocation.left.path)\n右侧：\(invocation.right.path)\n祖先：\(invocation.ancestor?.path ?? "未指定（二方合并）")\n\n输出：\(output.path)\n\n输入以只读方式打开；请在 Beyond Compare 中检查结果并保存。保存可能替换已有输出内容。"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "打开合并"); alert.addButton(withTitle: "取消")
                confirmingMerge = true
                let response = alert.runModal()
                confirmingMerge = false
                guard response == .alertFirstButtonReturn else { return }
                // Revalidate after the dialog; files or linked favorites may have changed while it was open.
                let checked = try BeyondCompare.invocation(preset, favorites: store.data.favorites, app: beyondCompareApplication())
                guard checked == invocation else { throw WorkspaceError.message("合并路径已变化，请重新启动并确认。") }
                invocation = checked
            }
            history.comparison.left = try FileReference(url: invocation.left)
            history.comparison.right = try FileReference(url: invocation.right)
            history.comparison.ancestor = try invocation.ancestor.map { try FileReference(url: $0) }
            history.comparison.outputPath = invocation.output?.path
            let process = Process()
            process.executableURL = invocation.executable
            process.arguments = invocation.arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let historyID = history.id
            process.terminationHandler = { [weak self] process in
                let code = process.terminationStatus
                Task { @MainActor in
                    guard let self else { return }
                    self.comparisonProcesses.removeValue(forKey: historyID)
                    if code >= 100 || code < 0 || process.terminationReason == .uncaughtSignal {
                        self.store.update { data in
                            if let i = data.comparisonHistory?.firstIndex(where: { $0.id == historyID }) {
                                data.comparisonHistory?[i].status = "工具报错"
                                data.comparisonHistory?[i].message = "Beyond Compare 退出码 \(code)，请检查应用许可、安装和资源访问权限。"
                            }
                        }
                        self.notice = "Beyond Compare 报错（退出码 \(code)），请查看比较历史。"
                    }
                }
            }
            comparisonProcesses[historyID] = process
            do { try process.run() } catch { comparisonProcesses.removeValue(forKey: historyID); throw error }
            history.status = "已启动"
            history.message = preset.mode == .merge ? "已打开交互式文件合并；请在 Beyond Compare 中检查并保存输出。此记录不代表已经保存或合并成功。" : "已向 Beyond Compare 发起只读比较；此状态不代表文件相同或比较完成。"
            store.recordComparison(history)
            notice = "已启动\(preset.mode.rawValue)"
            if startVisible { dismissStart?() }
        } catch {
            history.message = error.localizedDescription
            store.recordComparison(history)
            notice = error.localizedDescription
        }
    }
    func launchComparisonDraft() {
        do { launchComparison(try comparisonDraft.preset()) }
        catch { notice = error.localizedDescription }
    }
}
