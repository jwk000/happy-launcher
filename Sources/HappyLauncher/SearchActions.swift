import AppKit
import UniformTypeIdentifiers

enum SearchAction: String, Identifiable {
    case collect = "加入接力盘", runFlow = "用接力盘所选内容运行"
    case open = "打开", reveal = "在 Finder 中显示", path = "复制路径", pin = "贴到当前开始屏幕"
    case favorite = "加入收藏", float = "悬浮编辑", manage = "在管理中心查看", copy = "复制正文"
    case imageOCR = "识别图片文字", imagePin = "贴图到桌面", imageA = "设为图片 A", imageB = "设为图片 B"
    case batchFile = "添加到批量文件", processText = "打开文本工具"
    case bookmark = "收藏窗口（本次会话）", compareLeft = "设为比较左侧", compareRight = "设为比较右侧"
    var id: Self { self }
    var icon: String {
        switch self {
        case .collect: "tray.and.arrow.down"
        case .runFlow: "play"
        case .imageOCR: "text.viewfinder"
        case .imagePin: "photo"
        case .imageA,.imageB: "rectangle.split.2x1"
        case .batchFile: "square.stack.3d.up"
        case .processText: "text.alignleft"
        case .open: "return"
        case .reveal: "folder"
        case .path, .copy: "doc.on.doc"
        case .pin: "pin"
        case .favorite, .bookmark: "star"
        case .float: "pip.enter"
        case .manage: "sidebar.left"
        case .compareLeft, .compareRight: "arrow.left.arrow.right"
        }
    }
}

extension SearchCenter {
    func actions(for hit: SearchHit) -> [SearchAction] {
        var list: [SearchAction] = [.open]
        let writable = !model.store.isReadOnly
        switch hit.target {
        case .app(_, let bundle):
            if writable && !bundle.isEmpty { list.append(.pin) }
            list += [.reveal, .path]
        case .file(let url):
            list += [.reveal, .path, .collect]
            list += utilityActions(url)
            if writable { list += [.favorite, .pin] }
            list += [.compareLeft, .compareRight]
        case .window:
            if writable { list.append(.bookmark) }
        case .object(let kind, let key):
            if ["favorite","note","clip"].contains(kind) { list.append(.collect) }
            if kind == "handoffFlow" { list.append(.runFlow) }
            if kind == "note" { list += [.float, .copy, .processText] }
            if kind == "favorite", let value = model.store.data.favorites.first(where: { $0.id == key }), !value.isWeb {
                list += [.reveal, .path]
                list += utilityActions(URL(fileURLWithPath: value.location, isDirectory: false))
            }
            if ["project", "favorite", "clip"].contains(kind) { list.append(.manage) }
            if writable && !hit.pinned { list.append(.pin) }
        default: break
        }
        return list
    }

    private func utilityActions(_ url: URL) -> [SearchAction] {
        var actions = [SearchAction]()
        if let type = UTType(filenameExtension: url.pathExtension) {
            if type.conforms(to: .image) { actions += [.imagePin,.imageOCR,.imageA,.imageB] }
            if type.conforms(to: .text) || type.conforms(to: .json) { actions.append(.processText) }
        }
        if !model.batch.busy { actions.append(.batchFile) }
        return actions
    }

    func submit() {
        guard let hit = current else { return }
        if actionsVisible {
            let choices = actions(for: hit)
            guard choices.indices.contains(actionIndex) else { return }
            perform(choices[actionIndex], on: hit)
        } else { perform(.open, on: hit) }
    }

    private func finished(_ hit: SearchHit, restore: Bool = false) {
        remember(hit)
        model.closeSearch?(restore)
    }

    func perform(_ action: SearchAction, on hit: SearchHit) {
        actionsVisible = false
        message = ""
        do {
            switch action {
            case .collect:
                let item: HandoffItem
                switch hit.target {
                case .object("clip",let id):
                    guard let value = model.store.data.clips.first(where: { $0.id == id }) else { throw missing() }
                    item = try model.handoff.clip(value)
                case .object("note",let id):
                    guard let note = model.store.data.notes.first(where: { $0.id == id }) else { throw missing() }
                    item = .init(.text(note.text),note.title)
                case .object("favorite",let id):
                    guard let fav = model.store.data.favorites.first(where: { $0.id == id }) else { throw missing() }
                    item = fav.isWeb ? .init(.text(fav.location),fav.title) : .init(.file(try FileReference(favorite:fav)),"收藏")
                default: item = .init(.file(try FileReference(url:localURL(hit))),"万能搜索")
                }
                finished(hit,restore:true); model.handoff.receive([item])
            case .runFlow:
                guard case .object("handoffFlow",let id) = hit.target, let flow = model.handoff.flows.first(where: { $0.id == id }) else { throw missing() }
                finished(hit,restore:true); model.handoff.shortcut(flow)
            case .imageOCR, .imagePin, .imageA, .imageB:
                let url = try localURL(hit)
                finished(hit, restore: action == .imagePin)
                let side: Bool? = action == .imageA ? true : action == .imageB ? false : nil
                if action != .imagePin { model.manage(side == nil ? .shots : .imageCompare) }
                model.studio.load([url], side: side, autoOCR: action == .imageOCR, autoPin: action == .imagePin)
            case .batchFile:
                guard !model.batch.busy else { throw WorkspaceError.message("请等待批量任务结束。") }
                model.batch.add([try localURL(hit)])
                finished(hit); model.manage(.batch)
            case .processText:
                if case .object("note",let id) = hit.target {
                    guard let note = model.store.data.notes.first(where: { $0.id == id }) else { throw missing() }
                    model.textTools.receive(note.text)
                } else { model.textTools.receive(try TextTools.read(localURL(hit))) }
                finished(hit); model.manage(.textTools)
            case .open: try launch(hit)
            case .reveal:
                let url = try localURL(hit)
                finished(hit)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            case .path:
                model.copy(try localURL(hit).path)
                message = "已复制路径"
            case .favorite:
                try model.store.addFavorite(url: localURL(hit))
                loadObjects()
                message = "已加入文件收藏"
            case .compareLeft, .compareRight:
                let file = try FileReference(url: localURL(hit))
                let side = action == .compareLeft
                if side { model.comparisonDraft.left = file } else { model.comparisonDraft.right = file }
                model.comparisonDraft.mode = try FileKind.read(URL(fileURLWithPath: file.location)) == .folder ? .folders : .files
                finished(hit)
                model.filesPage = .compare
                model.manage(.files)
            case .pin:
                try pin(hit)
                refresh()
                message = "已贴到「\(model.store.activeWorkspace.name)」"
            case .bookmark:
                guard case .window(let id) = hit.target, let window = model.projects.windows.first(where: { $0.id == id }),
                      !window.appBundleID.isEmpty else { throw missing() }
                model.projects.bookmark(window)
                loadObjects()
                message = "已收藏到项目与窗口"
            case .float, .copy:
                guard case .object("note", let key) = hit.target, let value = model.store.data.notes.first(where: { $0.id == key })
                else { throw missing() }
                if action == .copy { model.copy(value.text); message = "已复制正文" }
                else { finished(hit, restore: true); model.desktop.show(.note(key)) }
            case .manage:
                guard case .object(let kind, let key) = hit.target else { return }
                try showObject(kind, key, hit)
            }
        } catch { message = error.localizedDescription }
    }

    private func missing() -> WorkspaceError { .message("此项目已失效，请刷新搜索结果。") }

    private func localURL(_ hit: SearchHit) throws -> URL {
        if let url = hit.pathURL, FileManager.default.fileExists(atPath: url.path) { return url }
        if case .object("favorite", let id) = hit.target,
           let value = model.store.data.favorites.first(where: { $0.id == id }) { return try value.resolvedURL() }
        throw missing()
    }

    private func showObject(_ kind: String, _ key: String, _ hit: SearchHit) throws {
        guard let definition = model.registry.cards[kind] else { throw missing() }
        finished(hit)
        if kind == "scene" { model.desk.review(key); return }
        if kind == "todo",let value = model.planner.item(key) { model.planner.show(value); return }
        if kind == "comparison" { model.filesPage = .presets; model.comparisonID = key; model.manage(.files); return }
        model.manage(definition.section, objectID: key)
    }

    private func pin(_ hit: SearchHit) throws {
        guard !model.store.isReadOnly else { throw WorkspaceError.message("工作空间为只读。") }
        let kind: String, id: String
        switch hit.target {
        case .app(_, let bundle):
            let url = try localURL(hit)
            guard !bundle.isEmpty else { throw missing() }
            kind = "project"
            if let existing = model.projects.entries.first(where: {
                $0.kind == "application" && $0.appBundleID == bundle && $0.resource?.location == url.path
            }) { id = existing.id }
            else {
                let entry = ProjectEntry(title: hit.title, kind: "application", resource: try FileReference(url: url), appBundleID: bundle)
                model.projects.save(entry)
                id = entry.id
            }
        case .file: kind = "favorite"; id = try model.store.addFavorite(url: localURL(hit))
        case .object(let name, let key): kind = name; id = key
        default: throw missing()
        }
        guard let definition = model.registry.cards[kind] else { throw missing() }
        model.highlightedCard = model.store.pinToActiveWorkspace(kind: kind, sourceID: id, size: definition.defaultSize)
    }

    private func launch(_ hit: SearchHit) throws {
        let originalSession = sessionID
        switch hit.target {
        case .ask(let request):
            guard !model.assistant.active else { throw WorkspaceError.message("请先结束正在进行的小乐操作。") }
            model.closeSearch?(false)
            model.desktop.show(.assistant)
            model.assistant.suggest(request)
        case .app(_, let bundle):
            let url = try localURL(hit)
            guard Bundle(url: url)?.bundleIdentifier == bundle else { throw missing() }
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first(where: { $0.bundleURL?.path == url.path }),
               app.activate(options: []) { finished(hit); return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
                Task { @MainActor in
                    guard let self, self.sessionID == originalSession else { return }
                    if let error { self.message = error.localizedDescription }
                    else { self.finished(hit) }
                }
            }
        case .file:
            let url = try localURL(hit)
            guard NSWorkspace.shared.open(url) else { throw WorkspaceError.message("无法打开文件，请检查默认应用与访问权限。") }
            finished(hit)
        case .window(let key):
            guard let window = model.projects.windows.first(where: { $0.id == key }) else { throw missing() }
            Task {
                do {
                    try await model.projects.activate(window)
                    if sessionID == originalSession { finished(hit) }
                } catch {
                    if active && sessionID == originalSession { message = error.localizedDescription; refresh() }
                }
            }
        case .running(let pid):
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
                  app.activate(options: []) else { throw missing() }
            finished(hit)
        case .page(let key):
            guard let section = ManagementSection(rawValue: key) else { throw missing() }
            let destination = AssistantArea.matching(input.term) == nil ? hit.title : input.term
            finished(hit)
            if section == .assistant { model.assistant.navigate(to: destination) }
            model.manage(section)
        case .workspace(let key):
            guard !model.store.isReadOnly, model.store.data.workspaces.contains(where: { $0.id == key }) else { throw missing() }
            model.store.update { $0.activeWorkspaceID = key }
            finished(hit)
            model.presentStart?()
        case .object("favorite", let key):
            guard let item = model.store.data.favorites.first(where: { $0.id == key }) else { throw missing() }
            let url = try item.resolvedURL()
            if !item.isWeb && item.kind == .folder {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
            } else if !NSWorkspace.shared.open(url) { throw WorkspaceError.message("无法打开收藏。") }
            finished(hit)
        case .object("clip", let key):
            guard let item = model.store.data.clips.first(where: { $0.id == key }), model.store.copyClip(item) else { throw missing() }
            finished(hit, restore: true)
        case .object("project", let key):
            guard let entry = model.projects.entries.first(where: { $0.id == key }) else { throw missing() }
            model.projects.open(entry, failure: { [weak self] error in
                if self?.sessionID == originalSession { self?.message = error }
            }) { [weak self] in
                if self?.sessionID == originalSession { self?.finished(hit) }
            }
        case .object(let kind, let key): try showObject(kind, key, hit)
        }
    }
}
