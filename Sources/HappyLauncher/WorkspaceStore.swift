import AppKit
import Combine
import SQLite3

enum AppPaths {
    static var dataDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_DATA_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HappyLauncher", isDirectory: true)
    }
}

struct Workspace: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var name: String
    // Older databases and sync peers require a group for every placement.
    var groups: [String] = ["常用入口"]
}

enum CardSize: String, Codable, CaseIterable {
    case medium = "M", large = "L", extraLarge = "XL", doubleExtraLarge = "XXL"

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        // Older workspaces and synced layouts can still contain single-line cards.
        guard let size = CardSize(rawValue: value == "S" ? "M" : value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "未知卡片尺寸 \(value)")
        }
        self = size
    }

    var columns: Int {
        switch self {
        case .medium, .large: 2
        case .extraLarge, .doubleExtraLarge: 4
        }
    }

    var rows: Int {
        switch self {
        case .medium: 1
        case .large, .extraLarge: 2
        case .doubleExtraLarge: 3
        }
    }
    var showsDetails: Bool { rows >= 2 }
}

struct CardPlacement: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var kind: String
    var sourceID: String
    var workspaceID: String
    var group: String
    var size: CardSize
}

enum NoteMode: String, CaseIterable, Sendable {
    case markdown = "Markdown"
    case json = "JSON"
    case yaml = "YAML"

    var icon: String {
        switch self {
        case .markdown: "text.alignleft"
        case .json: "curlybraces"
        case .yaml: "list.bullet.indent"
        }
    }
}

struct NoteDocument: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title = "新便签"
    var text = ""
    // Keep legacy payloads byte-stable until the user changes the mode. Sync compares encoded bytes.
    private(set) var jsonMode: Bool?
    private(set) var format: String?

    var mode: NoteMode {
        get { format.flatMap(NoteMode.init(rawValue:)) ?? (jsonMode == true ? .json : .markdown) }
        set {
            format = newValue.rawValue
            jsonMode = newValue == .json
        }
    }
}

struct ClipboardEntry: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var text: String
    var createdAt = Date()
    var retained = false
    var sourceApp: String?
    var sourceBundleID: String?
    var automatic: Bool?
    var image: ClipboardImage?

    func hasSameContent(as other: ClipboardEntry) -> Bool {
        image?.id == other.image?.id && text == other.text
    }
}

struct Favorite: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var location: String
    var isWeb: Bool
    var bookmark: Data?
    var fileKind: FileKind?

    func resolvedURL() throws -> URL {
        if isWeb {
            guard let url = URL(string: location), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
                throw WorkspaceError.message("请输入不含账号密码的 http 或 https 网址。")
            }
            return url
        }
        if let bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  relativeTo: nil, bookmarkDataIsStale: &stale),
               FileManager.default.fileExists(atPath: url.path) { return url }
        }
        guard FileManager.default.fileExists(atPath: location) else {
            throw WorkspaceError.message("文件或目录已移动，请在管理中心重新定位。")
        }
        return URL(fileURLWithPath: location)
    }
}

struct WorkspaceData: Codable, Equatable {
    static let currentVersion = 8
    var version = Self.currentVersion
    var workspaces = [Workspace(name: "我的工作台")]
    var activeWorkspaceID: String?
    var cards: [CardPlacement] = []
    var notes: [NoteDocument] = []
    var clips: [ClipboardEntry] = []
    var favorites: [Favorite] = []
    var importedCommands = false
    var clipboardSettings: ClipboardSettings?
    var comparisonPresets: [ComparisonPreset]?
    var comparisonHistory: [ComparisonHistory]?
    var beyondCompareAppPath: String?
    var projects: [ProjectEntry]?
    var repositories: [GitRepository]?
    var gitHistory: [GitHistoryEntry]?
    var lanSettings: LANSettings?
    var devices: [LANDevice]?
    var transferHistory: [LANTransferRecord]?
    var connectionHistory: [LANConnectionRecord]?
    var syncState: SyncState?
    var syncedCommands: [LauncherCommand]?
}

enum WorkspaceError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { text } else { nil } }
}

// Business objects and their sync revisions share one SQLite atomic snapshot.
// shortcut: Full snapshot writes suit personal workspaces; split into tables if revision volume makes writes costly.
final class WorkspaceDatabase {
    let vault: EncryptedVault
    private var savedImageIDs = Set<String>()
    var pendingImages: [String: Data] = [:]
    var url: URL { vault.url }

    init(directory: URL) throws { vault = try EncryptedVault.open(directory) }

    static func decode(_ data: Data) throws -> WorkspaceData {
        let value = try JSONDecoder().decode(WorkspaceData.self, from: data)
        guard (1...WorkspaceData.currentVersion).contains(value.version), !value.workspaces.isEmpty,
              value.workspaces.allSatisfy({ !$0.groups.isEmpty && Set($0.groups).count == $0.groups.count }),
              Set(value.workspaces.map(\.id)).count == value.workspaces.count else {
            throw WorkspaceError.message("工作空间版本不受支持或数据不完整，已停止写入，请恢复备份或升级应用。")
        }
        return value
    }
    func load(now: Date = Date()) throws -> WorkspaceData? {
        // Historical workspace copies must not extend the lifetime of temporary clips.
        for version in 1..<WorkspaceData.currentVersion {
            let name = "workspace-v\(version)-backup.json"
            guard let bytes = try vault.get(name), let clean = try Self.withoutHistory(bytes) else { continue }
            try vault.put(clean, name)
        }
        guard let data = try vault.get("workspace") else { return nil }
        var value = try Self.decode(data)
        if value.version < WorkspaceData.currentVersion {
            let name = "workspace-v\(value.version)-backup.json"
            if try vault.get(name) == nil { try vault.put(Self.withoutHistory(data) ?? data, name) }
            value.version = WorkspaceData.currentVersion
        }
        if let policy = value.clipboardSettings { value.clipboardSettings = policy.reviewed }
        savedImageIDs = Set(value.clips.compactMap { $0.image?.id })
        let cutoff = now.addingTimeInterval(-ClipboardSettings.lifetime)
        let count = value.clips.count
        value.clips.removeAll { !$0.retained && $0.createdAt <= cutoff }
        if value.clips.count != count { try save(value) }
        return value
    }

    // Preserve fields from old schemas, including ones this version no longer decodes.
    private static func withoutHistory(_ bytes: Data) throws -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              let clips = object["clips"] as? [[String: Any]] else { return nil }
        let kept = clips.filter { $0["retained"] as? Bool == true }
        guard kept.count != clips.count else { return nil }
        object["clips"] = kept
        return try JSONSerialization.data(withJSONObject: object)
    }
    func imageData(_ id: String) -> Data? { pendingImages[id] ?? (try? vault.get("image/" + id)) }

    func save(_ value: WorkspaceData) throws {
        let ids = Set(value.clips.compactMap { $0.image?.id })
        let bytes = try JSONEncoder().encode(value)
        try vault.transaction {
            for id in ids.subtracting(savedImageIDs) {
                guard let image = pendingImages[id] else { throw WorkspaceError.message("剪贴板图片数据缺失。") }
                try vault.put(image, "image/" + id)
            }
            for id in savedImageIDs.subtracting(ids) { try vault.remove("image/" + id) }
            try vault.put(bytes, "workspace")
        }
        savedImageIDs = ids
        pendingImages.removeAll()
    }
}

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published private(set) var data = WorkspaceData()
    @Published private(set) var saveStatus = "已保存"
    @Published var errorMessage = ""
    @Published private(set) var isReadOnly = false
    private var database: WorkspaceDatabase?
    var vault: EncryptedVault? { database?.vault }
    private var pendingSave: DispatchWorkItem?

    init(directory: URL = AppPaths.dataDirectory) {
        do {
            let database = try WorkspaceDatabase(directory: directory)
            let loaded = try database.load()
            self.database = database
            if let loaded { data = loaded }
        } catch {
            isReadOnly = true
            errorMessage = "无法读取工作空间，已停止写入：\(error.localizedDescription)"
            saveStatus = "只读模式"
        }
    }

    func stageClipboardImage(_ image: ClipboardImage, bytes: Data) {
        database?.pendingImages[image.id] = bytes
    }

    func clipboardImageData(_ image: ClipboardImage) -> Data? { database?.imageData(image.id) }

    var activeWorkspace: Workspace {
        data.workspaces.first { $0.id == data.activeWorkspaceID } ?? data.workspaces[0]
    }

    func update(_ change: (inout WorkspaceData) -> Void) {
        guard !isReadOnly else { return }
        change(&data)
        SyncCodec.recordLocal(&data)
        saveStatus = "保存中…"
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    // Publish only after durable commit; an incoming sync must never acknowledge a failed save.
    func commit(_ value: WorkspaceData) throws {
        guard !isReadOnly, let database else { throw WorkspaceError.message("工作空间只读，无法应用同步。") }
        pendingSave?.cancel(); pendingSave = nil
        try database.save(value)
        data = value; saveStatus = "已保存"; errorMessage = ""
    }

    @discardableResult func flush() -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        guard !isReadOnly, let database else { return false }
        do {
            try database.save(data)
            saveStatus = "已保存"
            errorMessage = ""
            return true
        } catch {
            saveStatus = "保存失败，草稿仍保留"
            errorMessage = error.localizedDescription
            return false
        }
    }

    func importCommandCards(_ commands: [LauncherCommand]) {
        guard !data.importedCommands else { return }
        let workspace = activeWorkspace
        update { state in
            state.cards += commands.map {
                CardPlacement(kind: "command", sourceID: $0.id, workspaceID: workspace.id,
                              group: workspace.groups.first ?? "常用入口", size: .medium)
            }
            state.importedCommands = true
        }
    }

    @discardableResult func pin(kind: String, sourceID: String, workspaceID: String, group: String? = nil, size: CardSize) -> String {
        let sourceID = kind == "clip" ? (retainClip(sourceID) ?? sourceID) : sourceID
        if let card = data.cards.first(where: { $0.kind == kind && $0.sourceID == sourceID && $0.workspaceID == workspaceID }) { return card.id }
        let legacyGroup = group ?? data.workspaces.first { $0.id == workspaceID }?.groups.first ?? "常用入口"
        let card = CardPlacement(kind: kind, sourceID: sourceID, workspaceID: workspaceID, group: legacyGroup, size: size)
        update { state in
            if kind == "clip", let index = state.clips.firstIndex(where: { $0.id == sourceID }) { state.clips[index].retained = true }
            state.cards.append(card)
        }
        return card.id
    }

    func unpin(_ id: String) { update { $0.cards.removeAll { $0.id == id } } }

    @discardableResult func createNote(title: String = "新便签", text: String = "") -> String {
        let note = NoteDocument(title: title, text: text)
        update { $0.notes.insert(note, at: 0) }
        return note.id
    }

    @discardableResult func addFavorite(url: URL) throws -> String {
        guard !isReadOnly else { throw WorkspaceError.message("工作空间为只读，无法添加收藏。") }
        if let existing = data.favorites.first(where: { $0.location == (url.isFileURL ? url.standardizedFileURL.path : url.absoluteString) || (url.isFileURL && !$0.isWeb && (try? $0.resolvedURL().resolvingSymlinksInPath().standardizedFileURL.path) == url.resolvingSymlinksInPath().standardizedFileURL.path) }) { return existing.id }
        var value = Favorite(title: url.isFileURL ? url.lastPathComponent : (url.host ?? "网址"),
                             location: url.isFileURL ? url.path : url.absoluteString, isWeb: !url.isFileURL)
        _ = try value.resolvedURL()
        if url.isFileURL {
            let reference = try FileReference(url: url)
            value.location = reference.location; value.bookmark = reference.bookmark
            value.fileKind = try FileKind.read(url)
        }
        update { $0.favorites.insert(value, at: 0) }
        return value.id
    }
}
