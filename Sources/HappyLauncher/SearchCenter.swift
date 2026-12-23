import AppKit
import Combine

/// One transient session shared by the full screen and the quick search window.
@MainActor
final class SearchCenter: NSObject, ObservableObject {
    unowned let model: LauncherModel
    private let defaults: UserDefaults
    @Published private(set) var apps: [SearchHit] = []
    @Published private(set) var aliases: [String: String]
    @Published private(set) var roots: [String]
    @Published private(set) var spotlightEnabled: Bool
    @Published private(set) var indexing = false
    @Published private(set) var indexStatus = ""
    @Published private(set) var hits: [SearchHit] = []
    @Published private(set) var busy = false
    @Published private(set) var position = 0
    @Published private(set) var recents: [String]
    @Published var message = ""
    @Published var text = "" { didSet { if oldValue != text { changed() } } }
    @Published var scope = SearchScope.all { didSet { if oldValue != scope { changed() } } }
    @Published var focus = UUID()
    @Published var actionsVisible = false
    @Published var actionIndex = 0
    @Published var cardsOnly = false
    private(set) var active = false
    private var touchedID: String?
    private var generation = UUID()
    private var indexRequest: Task<SearchIndex.FolderIndex, Never>?
    private var appRequest: Task<[SearchHit], Never>?
    private var workspace: [SearchHit] = []
    private var workspaceRequest: Task<[SearchHit], Never>?
    private var recentFiles: [SearchHit] = []
    private var recentRequest: Task<[SearchHit], Never>?
    private var localFiles: [SearchHit] = []
    private var suppliedFiles: [SearchHit] = []
    private var running: [SearchHit] = []
    private var windows: [SearchHit] = []
    private var ranked: Task<[SearchHit], Never>?
    private var fileRank: Task<[SearchHit], Never>?
    private var fileResults: [SearchHit] = []
    private var request: NSMetadataQuery?
    private var debounce: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var lastScan = Date.distantPast
    private(set) var sessionID = UUID()
    var current: SearchHit? { hits.indices.contains(position) ? hits[position] : nil }
    var input: SearchInput { SearchInput(text, scope: scope) }
    var currentScope: SearchScope { input.scope }
    var needsPermission: Bool { currentScope == .windows && !model.projects.permission }
    var fileCount: Int { localFiles.count }

    init(model: LauncherModel, defaults: UserDefaults = VaultPreferences.current) {
        self.model = model
        self.defaults = defaults
        aliases = defaults.dictionary(forKey: "search.appAliases") as? [String: String] ?? [:]
        roots = defaults.stringArray(forKey: "search.roots") ?? []
        spotlightEnabled = defaults.object(forKey: "search.spotlight") as? Bool ?? true
        recents = defaults.stringArray(forKey: "search.recent") ?? []
        super.init()
    }

    func preload(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastScan) > 60 else { return }
        lastScan = Date()
        appRequest?.cancel()
        let job = Task.detached(priority: .userInitiated) { SearchIndex.applications() }
        appRequest = job
        Task { [weak self] in
            let list = await job.value
            guard let self, !job.isCancelled else { return }
            apps = list
            updateRunning()
            publish()
        }
        reindexFiles()
    }

    func saveAlias(_ alias: String, id: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        aliases[id] = trimmed.isEmpty ? nil : trimmed
        defaults.set(aliases, forKey: "search.appAliases")
        updateRunning()
        publish()
    }
    func updateRoots(_ paths: [String]) {
        roots = paths
        defaults.set(roots, forKey: "search.roots")
        localFiles = []
        reindexFiles()
        if active { changed() }
    }
    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "加入搜索"
        guard panel.runModal() == .OK else { return }
        var paths = roots
        for url in panel.urls where !paths.contains(url.path) { paths.append(url.path) }
        updateRoots(paths)
    }
    func setSpotlight(_ enabled: Bool) {
        spotlightEnabled = enabled
        defaults.set(enabled, forKey: "search.spotlight")
        if active { changed() }
    }
    private func reindexFiles() {
        indexRequest?.cancel()
        indexing = !roots.isEmpty
        indexStatus = ""
        guard indexing else { return }
        let urls = roots.map { URL(fileURLWithPath: $0) }
        let job = Task.detached(priority: .utility) { SearchIndex.files(in: urls) }
        indexRequest = job
        Task { [weak self] in
            let index = await job.value
            guard let self, !job.isCancelled else { return }
            localFiles = index.hits
            indexStatus = (index.incomplete ? "已达到 50,000 项上限，请缩小目录范围。" : "")
                + (index.unavailable ? "有目录无法访问，请检查权限与路径。" : "")
            indexing = false
            if active { rankFiles() }
        }
    }

    func begin() {
        end()
        cardsOnly = false
        text = ""
        scope = .all
        active = true
        sessionID = UUID()
        focus = UUID()
        refresh()
        changed()
    }

    func refresh(force: Bool = false) {
        preload(force: force)
        updateRunning()
        loadObjects()
        let session = sessionID
        model.projects.refreshInBackground { [weak self] in
            guard let self, active, session == sessionID else { return }
            windows = model.projects.windows.map {
                SearchHit("window:" + $0.id, $0.title.isEmpty ? $0.appName : $0.title,
                          [$0.appName, $0.document].compactMap { $0 }.joined(separator: "  ·  "), "macwindow",
                          .windows, .window($0.id), aliases: [$0.appName] + SearchIndex.spellings($0.appName),
                          keywords: $0.document ?? "", running: true)
            }
            publish()
        }
        publish()
    }

    func end() {
        active = false
        generation = UUID()
        stopQuery()
        fileRank?.cancel()
        ranked?.cancel()
        workspaceRequest?.cancel()
        recentRequest?.cancel()
        recentFiles = []
        hits = []
        workspace = []
        windows = []
        suppliedFiles = []
        fileResults = []
        actionsVisible = false
        touchedID = nil
        position = 0
    }

    func selectScope(_ value: SearchScope) {
        if input.scope != scope || input.commandOnly || text.contains(":") || text.contains("：") {
            text = input.term
        }
        scope = value
        focus = UUID()
    }
    func move(_ amount: Int) {
        if actionsVisible {
            let count = current.map { actions(for: $0).count } ?? 0
            if count > 0 { actionIndex = (actionIndex + amount + count) % count }
        } else if !hits.isEmpty {
            position = (position + amount + hits.count) % hits.count
            touchedID = current?.id
        }
    }
    func showActions(for hit: SearchHit? = nil) {
        if let hit, let index = hits.firstIndex(where: { $0.id == hit.id }) { position = index }
        guard current != nil else { return }
        touchedID = current?.id
        actionIndex = 0
        actionsVisible.toggle()
    }
    func clearRecent() {
        recents = []
        recentRequest?.cancel()
        recentFiles = []
        defaults.removeObject(forKey: "search.recent")
        publish()
    }
    func remember(_ hit: SearchHit) {
        guard hit.scope != .windows else { return }
        recents = [hit.id] + Array(recents.filter { $0 != hit.id }.prefix(19))
        defaults.set(recents, forKey: "search.recent")
    }
    private func updateRunning() {
        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != getpid()
        }
        let paths = Set(runningApps.compactMap { $0.bundleURL?.path })
        let projectPins = Set(model.store.activeCards.filter { $0.kind == "project" }.map(\.sourceID))
        let appPins = Set(model.projects.entries.filter { $0.kind == "application" && projectPins.contains($0.id) }
            .compactMap { $0.resource?.location })
        var list = apps
        for i in list.indices {
            guard let url = list[i].pathURL else { continue }
            list[i].running = paths.contains(url.path)
            list[i].pinned = appPins.contains(url.path)
        }
        for app in runningApps {
            if let url = app.bundleURL, !list.contains(where: { $0.pathURL == url }),
               var item = SearchIndex.application(at: url) {
                item.running = true
                list.append(item)
            }
        }
        let projects = model.projects.entries.filter { $0.kind == "application" }
        for i in list.indices {
            let userAlias = aliases[list[i].id]
            let savedName = projects.first { $0.resource?.location == list[i].pathURL?.path }?.title
            list[i].customAlias = (userAlias ?? savedName).map(SearchIndex.normalize)
        }
        apps = list
        running = runningApps.map {
            let title = $0.localizedName ?? "运行中的应用"
            return SearchHit("pid:\($0.processIdentifier)", title, "运行中的应用 · 切回应用", "macwindow",
                             .windows, .running($0.processIdentifier), aliases: SearchIndex.spellings(title), running: true)
        }
    }

    func loadObjects() {
        let store = model.store
        let plans = model.planner.book.plans.filter { !$0.done }
        let scenes = model.desk.scenes
        let workflows = model.handoff.flows
        let pins = Set(store.activeCards.map { $0.kind + ":" + $0.sourceID })
        let data = store.data, commands = model.commands.commands, projects = model.projects.entries
        let git = model.git.repositories, comparisons = store.comparisonPresets, devices = model.devices.devices
        let installed = Set(apps.compactMap(\.pathURL?.path))
        let pages = model.registry.features.map { ($0.id.rawValue, $0.title, $0.icon, $0.id.keywords) }
        let icons = model.registry.cards.mapValues(\.icon)
        workspaceRequest?.cancel()
        let job = Task.detached(priority: .userInitiated) {
            var list: [SearchHit] = []
            func add(_ kind: String, _ id: String, _ title: String, _ detail: String, _ scope: SearchScope,
                     _ keywords: String = "", aliases: [String] = []) {
                let key = kind + ":" + id
                list.append(SearchHit(key, title, detail, icons[kind] ?? "doc", scope,
                                      .object(kind, id), aliases: aliases + SearchIndex.spellings(title),
                                      keywords: keywords, pinned: pins.contains(key)))
            }
            for scene in scenes { add("scene",scene.id.uuidString,scene.name,"工作现场 · 恢复预览",.tools,scene.next) }
            for plan in plans { add("todo",plan.id,plan.title,plan.event ? "日程" : "待办",.tools,plan.memo) }
            for flow in workflows { add("handoffFlow",flow.id,flow.name,"快捷工作流 · " + flow.summary,.tools,"工作流 workflow") }
            for feature in pages {
                list.append(SearchHit("page:" + feature.0, feature.1, "管理中心", feature.2, .tools,
                                      .page(feature.0), aliases: SearchIndex.spellings(feature.1), keywords: feature.3))
            }
            for area in AssistantArea.allCases where area != .ask {
                let title = area == .tasks ? "小乐任务" : area.rawValue
                list.append(SearchHit("assistant:" + title, title, "小乐助手 · " + area.aliases.dropFirst().joined(separator: " / "),
                                      "sparkles", .tools, .page(ManagementSection.assistant.rawValue),
                                      aliases: SearchIndex.spellings(title), keywords: area.aliases.joined(separator: " ")))
            }
            for item in data.notes { add("note", item.id, item.title, "便签 · " + item.mode.rawValue, .notes, item.text) }
            for item in data.clips where item.retained {
                add("clip", item.id, item.title, "保留的剪贴片段", .notes, item.text)
            }
            for item in commands {
                add("command", item.id, item.name, "命令 · " + item.resolvedKind.title, .tools,
                    item.description ?? "", aliases: item.aliases ?? [])
            }
            for item in data.favorites {
                add("favorite", item.id, item.title, "收藏 · " + item.location, .files, item.location)
                if !item.isWeb { list[list.count - 1].duplicateKey = "file:" + item.location }
            }
            for item in projects where item.kind != "application" || !installed.contains(item.resource?.location ?? "") {
                add("project", item.id, item.title, item.resource?.location ?? "收藏窗口", .tools, item.resource?.location ?? "")
            }
            for item in git { add("git", item.id, item.title, "Git · " + item.resource.location, .tools, item.resource.location) }
            for item in comparisons { add("comparison", item.id, item.title, item.mode.rawValue, .tools, item.searchText) }
            for item in devices { add("device", item.id, item.name, "已配对设备", .tools, item.address.label) }
            for item in data.workspaces {
                list.append(SearchHit("space:" + item.id, item.name, "工作空间", "square.grid.2x2", .tools, .workspace(item.id),
                                      aliases: SearchIndex.spellings(item.name)))
            }
            return list
        }
        workspaceRequest = job
        Task { [weak self] in
            let result = await job.value
            guard let self, active, !job.isCancelled else { return }
            workspace = result
            publish()
        }
        recentRequest?.cancel()
        let history = recents
        let files = Task.detached(priority: .utility) {
            history.compactMap { key -> SearchHit? in
                guard key.hasPrefix("file:"), !Task.isCancelled else { return nil }
                return SearchIndex.existingFile(String(key.dropFirst(5)))
            }
        }
        recentRequest = files
        Task { [weak self] in
            let result = await files.value
            guard let self, active, !files.isCancelled else { return }
            recentFiles = result
            publish()
        }
    }

    func rescan() { refresh(force: true); changed() }

    private var leRequest:String? {
        let raw = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard raw.hasPrefix("小乐") || raw.hasPrefix(">") else { return nil }
        let body = String(raw.dropFirst(raw.hasPrefix("小乐") ? 2 : 1)).leTrim
        return body.isEmpty || body == "助手" ? nil : body
    }

    private func changed() {
        guard active else { return }
        generation = UUID()
        stopQuery()
        actionsVisible = false
        position = 0
        message = ""
        touchedID = nil
        hits = []
        fileResults = []
        suppliedFiles = []
        publish()
        if leRequest != nil { return }
        rankFiles()
        let query = input
        guard spotlightEnabled, query.literalPath == nil,
              query.scope == .files || query.scope == .all && !query.term.isEmpty else { return }
        let token = generation
        busy = true
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(125))
            guard !Task.isCancelled, let self, token == generation else { return }
            startSpotlight(query)
        }
    }

    private func rankFiles() {
        fileRank?.cancel()
        let query = input
        guard (!localFiles.isEmpty || query.literalPath != nil),
              query.scope == .files || query.scope == .all && !query.term.isEmpty else { return }
        let files = localFiles, recent = recents, token = generation
        let job = Task.detached(priority: .userInitiated) {
            if let path = query.literalPath, let hit = SearchIndex.existingFile(path) { return [hit] }
            return SearchIndex.rank([files], input: query, recent: recent)
        }
        fileRank = job
        Task { [weak self] in
            let list = await job.value
            guard let self, token == generation, !job.isCancelled else { return }
            fileResults = list
            publish()
        }
    }

    private func publish() {
        guard active else { return }
        ranked?.cancel()
        if let request = leRequest {
            hits = [SearchHit("assistant-request",request,"问小乐 · 回车生成计划，确认后执行","sparkles",.tools,.ask(request))]
            position = 0; busy = false; return
        }
        let query = input, recent = recents, token = generation
        let fallback = query.scope == .windows ? running.filter { app in
            !windows.contains { $0.subtitle == app.title || $0.subtitle.hasPrefix(app.title + "  ·  ") }
        } : []
        let sources = [apps, windows, fallback, workspace, recentFiles, suppliedFiles, fileResults]
        let job = Task.detached(priority: .userInitiated) {
            if query.literalPath != nil { return sources.last ?? [] }
            return SearchIndex.rank(sources, input: query, recent: recent, limit: query.scope == .apps ? 1000 : 120)
        }
        ranked = job
        Task { [weak self] in
            let list = await job.value
            guard let self, token == generation, !job.isCancelled, active else { return }
            hits = list
            if let touchedID, let index = list.firstIndex(where: { $0.id == touchedID }) {
                position = index
            } else {
                position = 0
                actionsVisible = false
            }
        }
    }

    // Only query filenames in the user's Spotlight index. Never interpolate a query language.
    private func startSpotlight(_ query: SearchInput) {
        let search = NSMetadataQuery()
        search.searchScopes = [NSMetadataQueryUserHomeScope]
        let name = NSMetadataItemFSNameKey
        if query.term.isEmpty {
            search.predicate = NSPredicate(format: "kMDItemLastUsedDate >= %@", Date().addingTimeInterval(-30 * 86400) as NSDate)
        } else {
            let parts = query.parts.prefix(8).map { NSPredicate(format: "%K CONTAINS[cd] %@", name, $0) }
            guard let first = parts.first else { busy = false; return }
            search.predicate = parts.count == 1 ? first : NSCompoundPredicate(andPredicateWithSubpredicates: parts)
        }
        search.sortDescriptors = [NSSortDescriptor(key: "kMDItemLastUsedDate", ascending: false)]
        request = search
        NotificationCenter.default.addObserver(self, selector: #selector(spotlightFinished(_:)),
                                                name: .NSMetadataQueryDidFinishGathering, object: search)
        guard search.start() else { stopQuery(); return }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.collectSpotlight()
        }
    }

    @objc private func spotlightFinished(_ notification: Notification) {
        guard notification.object as? NSMetadataQuery === request else { return }
        collectSpotlight()
    }

    private func collectSpotlight() {
        guard let request else { return }
        request.disableUpdates()
        var found: [SearchHit] = []
        let home = NSHomeDirectory() + "/"
        for i in 0..<min(request.resultCount, 1200) {
            guard let item = request.result(at: i) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  path.hasPrefix(home), !path.hasPrefix(home + "Library/"),
                  !path.contains("/."), !path.contains(".app/"), !path.hasSuffix(".app") else { continue }
            let type = item.value(forAttribute: "kMDItemContentType") as? String
            found.append(SearchIndex.file(URL(fileURLWithPath: path, isDirectory: type == "public.folder"), folder: type == "public.folder"))
            if found.count == 240 { break }
        }
        stopQuery()
        suppliedFiles = found
        publish()
    }
    private func stopQuery() {
        debounce?.cancel()
        timeout?.cancel()
        if let request {
            NotificationCenter.default.removeObserver(self, name: .NSMetadataQueryDidFinishGathering, object: request)
            request.stop()
        }
        request = nil
        busy = false
    }
}
