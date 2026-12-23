import Foundation

enum SearchScope: String, CaseIterable, Identifiable, Sendable {
    case all = "全部", apps = "应用", files = "文件", windows = "窗口", notes = "记录", tools = "工具"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .all: "magnifyingglass"
        case .apps: "square.grid.2x2"
        case .files: "folder"
        case .windows: "macwindow"
        case .notes: "note.text"
        case .tools: "wrench.and.screwdriver"
        }
    }
}

struct SearchInput: Equatable, Sendable {
    var scope: SearchScope
    var term: String
    var commandOnly = false
    var literalPath: String?
    var parts: [String] { term.split(whereSeparator: \.isWhitespace).map(String.init) }
    init(_ text: String, scope: SearchScope) {
        self.scope = scope
        term = SearchIndex.normalize(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("/") || raw.hasPrefix("~/") {
            literalPath = (raw as NSString).expandingTildeInPath
        }
        guard let colon = term.firstIndex(of: ":") else { return }
        switch term[..<colon] {
        case "app", "应用": self.scope = .apps
        case "file", "文件": self.scope = .files
        case "win", "窗口": self.scope = .windows
        case "note", "便签", "记录": self.scope = .notes
        case "cmd", "命令": self.scope = .tools; commandOnly = true
        case "tool", "工具": self.scope = .tools
        default: return
        }
        term = String(term[term.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        if self.scope == .files, let index = raw.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let value = String(raw[raw.index(after: index)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("/") || value.hasPrefix("~/") { literalPath = (value as NSString).expandingTildeInPath }
        }
    }
}

struct SearchHit: Identifiable, Sendable {
    enum Target: Sendable, Equatable {
        case ask(String)
        case app(URL, String), file(URL), window(String), running(Int32)
        case object(String, String), page(String), workspace(String)
    }
    let id: String
    let title: String
    let subtitle: String
    let icon: String
    let scope: SearchScope
    let target: Target
    let normalized: String
    let keywords: String
    var aliases: [String]
    var duplicateKey: String?
    var customAlias: String?
    var pinned: Bool
    var running: Bool

    init(_ id: String, _ title: String, _ subtitle: String, _ icon: String, _ scope: SearchScope,
         _ target: Target, aliases: [String] = [], keywords: String = "", pinned: Bool = false, running: Bool = false) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.scope = scope
        self.target = target
        self.normalized = SearchIndex.normalize(title)
        self.aliases = aliases.map(SearchIndex.normalize)
        self.keywords = SearchIndex.normalize(keywords)
        self.pinned = pinned
        self.running = running
    }

    var primary: String {
        switch target {
        case .ask: "生成小乐计划"
        case .app: running ? "切回" : "启动"
        case .window, .running: "切回"
        case .object("command", _): "查看命令"
        case .object("clip", _): "复制"
        case .object("comparison", _): "查看预设"
        case .workspace: "切换"
        default: "打开"
        }
    }
    var pathURL: URL? {
        switch target {
        case .app(let url, _), .file(let url): url
        default: nil
        }
    }
}

enum SearchIndex {
    static func normalize(_ value: String) -> String {
        value.folding(options: [.widthInsensitive, .diacriticInsensitive, .caseInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }

    static func spellings(_ title: String) -> [String] {
        let text = title.prefix(120)
        var forms: [String] = []
        let initials = text.split { !$0.isLetter && !$0.isNumber }.compactMap(\.first)
        if initials.count >= 2 { forms.append(String(initials)) }
        if text.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }),
           let latin = String(text).applyingTransform(.mandarinToLatin, reverse: false) {
            let parts = normalize(latin).split { !$0.isLetter && !$0.isNumber }
            forms.append(parts.joined())
            forms.append(String(parts.compactMap(\.first)))
        }
        return forms
    }

    static func score(_ item: SearchHit, term: String, words: [String]) -> Int? {
        guard !words.isEmpty else { return 0 }
        if item.normalized == term { return 1000 }
        if item.customAlias == term { return 960 }
        if item.aliases.contains(term) { return 900 }
        var total = 0
        for word in words {
            if item.normalized.hasPrefix(word) { total += 770 }
            else if item.customAlias?.hasPrefix(word) == true || item.aliases.contains(where: { $0.hasPrefix(word) }) { total += 660 }
            else if item.normalized.contains(word) { total += 580 }
            else if item.aliases.contains(where: { $0.contains(word) }) { total += 490 }
            else if item.keywords.contains(word) { total += 310 }
            else if item.scope != .files && word.count >= 3 && isSubsequence(word, of: item.normalized) { total += 160 }
            else { return nil }
        }
        return total / words.count
    }

    private static func isSubsequence(_ query: String, of text: String) -> Bool {
        var i = query.startIndex
        for letter in text where letter == query[i] {
            i = query.index(after: i)
            if i == query.endIndex { return true }
        }
        return false
    }

    static func rank(_ sources: [[SearchHit]], input: SearchInput, recent: [String], limit: Int = 100) -> [SearchHit] {
        let words = input.parts
        var best: [(score: Int, order: Int, hit: SearchHit)] = []
        var seen = Set<String>()
        var order = 0
        for source in sources {
            for hit in source {
                if Task.isCancelled { return [] }
                guard input.scope == .all || input.scope == hit.scope else { continue }
                if input.commandOnly {
                    guard case .object("command", _) = hit.target else { continue }
                }
                guard var value = score(hit, term: input.term, words: words), seen.insert(hit.duplicateKey ?? hit.id).inserted else { continue }
                if let index = recent.firstIndex(of: hit.id) { value += max(1, 42 - index) }
                if hit.pinned { value += 24 }
                if hit.running { value += 14 }
                if hit.scope == .apps { value += 8 }
                if value > 0 && hit.customAlias == input.term { value += 16 }
                if case .page = hit.target { value += 12 }
                if case .object("command", _) = hit.target { value -= 15 }
                if words.isEmpty, input.scope == .all, !hit.pinned && !hit.running && !recent.contains(hit.id),
                   hit.scope != .apps { continue }
                best.append((value, order, hit))
                order += 1
            }
        }
        best.sort { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        return best.prefix(limit).map(\.hit)
    }

    static let applicationRoots = ["/Applications", "/System/Applications",
                                   "/System/Library/CoreServices/Applications",
                                   NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0) }
    static func applications(roots: [URL] = applicationRoots) -> [SearchHit] {
        let fm = FileManager.default
        var urls: [URL] = []
        if roots == applicationRoots { urls.append(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")) }
        for root in roots {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                if Task.isCancelled { return [] }
                if files.level >= 6 { files.skipDescendants() }
                if url.pathExtension.lowercased() == "app" { urls.append(url); files.skipDescendants() }
            }
        }
        return urls.compactMap { application(at: $0) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func application(at url: URL) -> SearchHit? {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              id != "com.happyelements.HappyLauncher", bundle.executableURL != nil,
              bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { return nil }
        let filename = url.deletingPathExtension().lastPathComponent
        let display = FileManager.default.displayName(atPath: url.path)
        let title = display.lowercased().hasSuffix(".app") ? String(display.dropLast(4)) : display
        var aliases = [filename, bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""]
        switch id.lowercased() {
        case "com.microsoft.vscode": aliases += ["vscode", "code"]
        case "com.apple.finder": aliases += ["访达", "finder"]
        case "com.apple.terminal": aliases += ["终端", "terminal"]
        case "com.google.chrome": aliases += ["谷歌浏览器", "chrome"]
        case "com.apple.systempreferences": aliases += ["设置", "系统设置"]
        case "com.tencent.xinwechat": aliases += ["微信", "wechat"]
        case "com.bytedance.macos.feishu": aliases += ["飞书", "feishu"]
        default: break
        }
        aliases += spellings(title)
        return SearchHit("app:" + url.path, title, url.path, "app", .apps, .app(url, id),
                         aliases: aliases, keywords: id)
    }

    static func existingFile(_ path: String) -> SearchHit? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: isDirectory.boolValue).standardizedFileURL
        if url.pathExtension.lowercased() == "app" { return application(at: url) }
        return file(url, folder: isDirectory.boolValue)
    }

    static func file(_ url: URL, folder: Bool) -> SearchHit {
        SearchHit("file:" + url.path, url.lastPathComponent, url.deletingLastPathComponent().path,
                  folder ? "folder.fill" : "doc.text", .files, .file(url), keywords: url.path)
    }

    struct FolderIndex: Sendable {
        var hits: [SearchHit] = []
        var incomplete = false
        var unavailable = false
    }
    static func files(in roots: [URL], limit: Int = 50000) -> FolderIndex {
        let excluded: Set<String> = ["node_modules", "DerivedData", "target", "Library"]
        var output = FolderIndex()
        var visited = Set<String>()
        for root in roots {
            if Task.isCancelled { return FolderIndex() }
            let base = root.standardizedFileURL
            guard FileManager.default.isReadableFile(atPath: base.path) else { output.unavailable = true; continue }
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .isPackageKey]
            guard let iterator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: Array(keys),
                                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                                 errorHandler: { _, _ in output.unavailable = true; return true }) else {
                output.unavailable = true; continue
            }
            for case let url as URL in iterator {
                if Task.isCancelled { return FolderIndex() }
                if output.hits.count >= limit { output.incomplete = true; return output }
                guard let info = try? url.resourceValues(forKeys: keys), info.isSymbolicLink != true else {
                    iterator.skipDescendants(); continue
                }
                let directory = info.isDirectory == true
                if directory && (excluded.contains(url.lastPathComponent) || url.pathExtension.lowercased() == "app") {
                    iterator.skipDescendants(); continue
                }
                guard (directory || info.isRegularFile == true), visited.insert(url.path).inserted else { continue }
                output.hits.append(file(url, folder: directory && info.isPackage != true))
            }
        }
        return output
    }
}
