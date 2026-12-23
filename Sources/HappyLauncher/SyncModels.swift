import Foundation
import CryptoKit

enum SyncKind: String, Codable, CaseIterable {
    case layout, note, clip, command, favorite, project, git, comparison
    var title: String { switch self {
    case .layout: "工作空间与布局"; case .note: "便签"; case .clip: "保留片段"; case .command: "命令定义"
    case .favorite: "文件与网址收藏"; case .project: "项目入口"; case .git: "Git 仓库入口"; case .comparison: "比较预设"
    } }
}
struct SyncLayout: Codable, Equatable { var workspace: Workspace; var cards: [CardPlacement] }
struct SyncRevision: Codable, Equatable, Identifiable {
    var id: String
    var key: String
    var parents: [String]
    var author: String
    var payload: Data?
    var date: Date
    var schema = 1
    static func make(key: String, parents: [String], author: String, payload: Data?) -> Self {
        var revision = Self(id: "", key: key, parents: parents.sorted(), author: author, payload: payload, date: Date())
        revision.id = revision.digest; return revision
    }
    var digest: String { var value = self; value.id = ""; return SyncCodec.hash((try? SyncCodec.encode(value)) ?? Data()) }
    var kind: SyncKind? { SyncKind(rawValue: String(key.split(separator: ":", maxSplits: 1).first ?? "")) }
    var objectID: String { String(key.split(separator: ":", maxSplits: 1).last ?? "") }
}
struct SyncProfile: Codable, Equatable, Identifiable {
    var id: String // paired device fingerprint
    var paused = true
    var keys: Set<String> = []
    var receiveKinds: Set<String> = []
    var waiting = false
    var lastExchange: Date?
    var relayURL = ""
    var relayFingerprint = ""
    var relayEnabled: Bool? // Explicit opt-in; absent in older workspaces.
    var automaticRecovery: Bool?
}
struct SyncBatch: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var version = 1
    var revisions: [SyncRevision]
}
struct SyncPending: Codable, Equatable, Identifiable {
    var id: String { batch.id }
    var peer: String
    var batch: SyncBatch
    var date = Date()
}
struct SyncHistory: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var peer: String
    var date = Date()
    var result: String
    var detail: String
}
struct SyncState: Codable, Equatable {
    var author = UUID().uuidString
    var revisions: [String: SyncRevision] = [:]
    var applied: [String: String] = [:]
    var profiles: [SyncProfile] = []
    var pending: [SyncPending] = []
    var history: [SyncHistory] = []
    var receipts: [String: SyncReceipt]?
    var receivedBatchIDs: [String] = []
    var foreignCommands: Set<String> = []
    var executionApprovals: [String: String] = [:]
}

enum SyncCodec {
    static let maximumBatch = 8 * 1024 * 1024
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return try encoder.encode(value)
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func unbound(_ source: FileReference) -> FileReference { var value = source; value.location = ""; value.bookmark = nil; return value }
    static func portable(_ command: LauncherCommand) -> LauncherCommand {
        var value = command; value.workingDirectory = nil; value.environment = nil
        value.parameters = value.parameters?.map { var p = $0; if p.type == .password { p.defaultValue = "" }; return p }
        return value
    }
    // A remote layout cannot resolve image blobs stored only on this Mac.
    private static func localImageCardIDs(_ state: WorkspaceData) -> Set<String> {
        let images = Set(state.clips.filter { $0.image != nil }.map(\.id))
        return Set(state.cards.filter { $0.kind == "clip" && images.contains($0.sourceID) }.map(\.id))
    }
    static func objects(_ state: WorkspaceData) -> [String: Data] {
        var result: [String: Data] = [:]
        func put<T: Encodable>(_ kind: SyncKind, _ id: String, _ value: T) { if let data = try? encode(value) { result[kind.rawValue + ":" + id] = data } }
        let localCards = localImageCardIDs(state)
        for space in state.workspaces {
            // Device trust, live windows and local feature cards stay on their originating device.
            let cards = state.cards.filter { $0.workspaceID == space.id && SyncKind(rawValue: $0.kind) != nil && $0.kind != "layout" && !localCards.contains($0.id) }
            put(.layout, space.id, SyncLayout(workspace: space, cards: cards))
        }
        for note in state.notes { put(.note, note.id, note) }
        for clip in state.clips where clip.retained && clip.image == nil { var value = clip; value.sourceApp = nil; value.sourceBundleID = nil; value.automatic = nil; put(.clip, clip.id, value) }
        for command in state.syncedCommands ?? [] { put(.command, command.id, portable(command)) }
        for favorite in state.favorites { var value = favorite; value.bookmark = nil; if !value.isWeb { value.location = "" }; put(.favorite, value.id, value) }
        for project in state.projects ?? [] where project.kind != "window" { var value = project; value.resource = value.resource.map(unbound); value.windowID = nil; value.windowSession = nil; put(.project, value.id, value) }
        for repo in state.repositories ?? [] { var value = repo; value.resource = unbound(value.resource); put(.git, value.id, value) }
        for preset in state.comparisonPresets ?? [] { var value = preset; value.left = unbound(value.left); value.right = unbound(value.right); value.ancestor = value.ancestor.map(unbound); value.outputPath = nil; put(.comparison, value.id, value) }
        return result
    }
    static func title(key: String, data: Data?) -> String {
        guard let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return key + " · 已删除" }
        return object["title"] as? String ?? object["name"] as? String ?? (object["workspace"] as? [String: Any])?["name"] as? String ?? key
    }
    static func preview(_ revision: SyncRevision) -> String {
        guard let data = revision.payload else { return "删除此对象" }
        if revision.kind == .note, let note = try? JSONDecoder().decode(NoteDocument.self, from: data) { return note.title + "\n\n" + note.text }
        if revision.kind == .clip, let clip = try? JSONDecoder().decode(ClipboardEntry.self, from: data) { return clip.title + "\n\n" + clip.text }
        if revision.kind == .command, let command = try? JSONDecoder().decode(LauncherCommand.self, from: data) {
            return command.name + "\n" + (command.description ?? "") + "\n\n" + (command.resolvedKind == .workflow ? (command.steps ?? []).map { $0.name + "\n" + $0.script }.joined(separator: "\n\n") : command.resolvedKind == .quicklink ? (command.urlTemplate ?? "") : command.script)
        }
        if let object = try? JSONSerialization.jsonObject(with: data), let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) { return String(decoding: pretty, as: UTF8.self) }
        return String(decoding: data, as: UTF8.self)
    }
    static func dependencies(key: String, payload: Data?) -> Set<String> {
        guard key.hasPrefix("layout:"), let payload, let layout = try? JSONDecoder().decode(SyncLayout.self, from: payload) else { return [] }
        return Set(layout.cards.map { $0.kind + ":" + $0.sourceID })
    }
    static func recordLocal(_ data: inout WorkspaceData) {
        guard var sync = data.syncState else { return }
        let objects = objects(data)
        for key in Set(objects.keys).union(sync.applied.keys) {
            let previous = sync.applied[key].flatMap { sync.revisions[$0] }
            // Unknown schemas remain intact and cannot be overwritten by an older projection.
            if let previous, previous.schema != 1 || previous.kind == nil { continue }
            if previous == nil || previous?.payload != objects[key] {
                // Reading a legacy S card as M alone should not create a competing layout revision.
                if previous?.kind == .layout, let payload = previous?.payload, let current = objects[key],
                   let layout = try? JSONDecoder().decode(SyncLayout.self, from: payload),
                   (try? encode(layout)) == current { continue }
                let revision = SyncRevision.make(key: key, parents: previous.map { [$0.id] } ?? [], author: sync.author, payload: objects[key])
                sync.revisions[revision.id] = revision; sync.applied[key] = revision.id
            }
        }
        data.syncState = sync
    }
    static func heads(_ revisions: [String: SyncRevision], key: String) -> [SyncRevision] {
        let values = revisions.values.filter { $0.key == key }
        let parents = Set(values.flatMap(\.parents))
        return values.filter { !parents.contains($0.id) }.sorted { $0.id < $1.id }
    }
    static func validate(_ batch: SyncBatch) throws {
        guard batch.version == 1, UUID(uuidString: batch.id) != nil, batch.revisions.count <= 20000,
              try encode(batch).count <= maximumBatch else { throw WorkspaceError.message("同步版本或批次容量不受支持。") }
        var index: [String: SyncRevision] = [:]
        for revision in batch.revisions {
            guard revision.key.utf8.count <= 256, revision.key.split(separator: ":", maxSplits: 1).count == 2,
                  revision.id == revision.digest, revision.parents.count <= 128, index[revision.id] == nil,
                  revision.author.count <= 128 else { throw WorkspaceError.message("同步修订标识、内容摘要或父修订无效。") }
            index[revision.id] = revision
        }
        // Sender transmits complete ancestry for each selected object. Reject broken graphs and cycles.
        var visited = Set<String>(), visiting = Set<String>()
        func visit(_ id: String, depth: Int) throws {
            if visited.contains(id) { return }
            guard depth < 1024, !visiting.contains(id), let value = index[id] else { throw WorkspaceError.message("同步修订链不完整或存在循环。") }
            visiting.insert(id)
            for parent in value.parents {
                guard index[parent]?.key == value.key else { throw WorkspaceError.message("父修订属于不同对象。") }
                try visit(parent, depth: depth + 1)
            }
            visiting.remove(id); visited.insert(id)
        }
        for id in index.keys { try visit(id, depth: 0) }
    }
    static func apply(_ revision: SyncRevision, to state: inout WorkspaceData) throws {
        guard revision.schema == 1, let kind = revision.kind else { throw WorkspaceError.message("此对象需要更新版本，原始修订已保留。") }
        let id = revision.objectID
        func decoded<T: Decodable & Identifiable>(_ type: T.Type) throws -> T? where T.ID == String {
            guard let payload = revision.payload else { return nil }
            let value = try JSONDecoder().decode(type, from: payload)
            guard value.id == id else { throw WorkspaceError.message("对象 ID 与修订不一致。") }; return value
        }
        func replace<T: Identifiable>(_ value: T?, in values: inout [T]) where T.ID == String {
            if let index = values.firstIndex(where: { $0.id == id }) { if let value { values[index] = value } else { values.remove(at: index) } }
            else if let value { values.append(value) }
        }
        switch kind {
        case .layout:
            if let payload = revision.payload {
                let layout = try JSONDecoder().decode(SyncLayout.self, from: payload)
                let localCards = localImageCardIDs(state)
                guard layout.workspace.id == id, !layout.workspace.groups.isEmpty, Set(layout.workspace.groups).count == layout.workspace.groups.count,
                      layout.cards.count <= 5000, Set(layout.cards.map(\.id)).count == layout.cards.count,
                      layout.cards.allSatisfy({ !localCards.contains($0.id) && $0.workspaceID == id && layout.workspace.groups.contains($0.group) && SyncKind(rawValue: $0.kind) != nil && $0.kind != "layout" }),
                      !state.cards.contains(where: { $0.workspaceID != id && layout.cards.map(\.id).contains($0.id) }) else { throw WorkspaceError.message("布局数据无效或卡片 ID 冲突。") }
                replace(layout.workspace, in: &state.workspaces)
                state.cards.removeAll { $0.workspaceID == id && SyncKind(rawValue: $0.kind) != nil && !localCards.contains($0.id) }; state.cards += layout.cards
            } else {
                guard state.workspaces.count > 1 || !state.workspaces.contains(where: { $0.id == id }) else { throw WorkspaceError.message("不能删除最后一个工作空间，请先新建一个工作空间。") }
                state.workspaces.removeAll { $0.id == id }; state.cards.removeAll { $0.workspaceID == id }
                if state.activeWorkspaceID == id { state.activeWorkspaceID = state.workspaces.first?.id }
            }
        case .note: replace(try decoded(NoteDocument.self), in: &state.notes)
        case .clip:
            let value = try decoded(ClipboardEntry.self)
            guard value?.image == nil, value == nil || value?.retained == true,
                  !state.clips.contains(where: { $0.id == id && $0.image != nil }) else {
                throw WorkspaceError.message("只允许同步明确保留的文字片段。")
            }
            replace(value, in: &state.clips)
        case .command:
            var value = try decoded(LauncherCommand.self).map(portable)
            let local = state.syncedCommands?.first { $0.id == id }
            value?.environment = local?.environment; value?.workingDirectory = local?.workingDirectory
            if state.syncedCommands == nil { state.syncedCommands = [] }; replace(value, in: &state.syncedCommands!)
            state.syncState?.foreignCommands.insert(id); state.syncState?.executionApprovals.removeValue(forKey: id)
        case .favorite:
            var value = try decoded(Favorite.self); let local = state.favorites.first { $0.id == id }
            value?.bookmark = nil
            if value?.isWeb == false { value?.location = local?.isWeb == false ? local!.location : ""; value?.bookmark = local?.isWeb == false ? local?.bookmark : nil }
            if let value, value.isWeb { _ = try value.resolvedURL() }
            replace(value, in: &state.favorites)
        case .project:
            var value = try decoded(ProjectEntry.self); let local = state.projects?.first { $0.id == id }
            guard value?.kind != "window" else { throw WorkspaceError.message("窗口会话不能同步。") }
            let portableResource = value?.resource.map(unbound); value?.resource = portableResource; if let local { value?.resource = local.resource }
            value?.windowSession = nil; value?.windowID = nil
            if state.projects == nil { state.projects = [] }; replace(value, in: &state.projects!)
        case .git:
            var value = try decoded(GitRepository.self); if let resource = value?.resource { value?.resource = state.repositories?.first { $0.id == id }?.resource ?? unbound(resource) }
            if state.repositories == nil { state.repositories = [] }; replace(value, in: &state.repositories!)
        case .comparison:
            var value = try decoded(ComparisonPreset.self); let local = state.comparisonPresets?.first { $0.id == id }
            if let resource = value?.left { value?.left = local?.left ?? unbound(resource) }
            if let resource = value?.right { value?.right = local?.right ?? unbound(resource) }
            value?.ancestor = local?.ancestor; value?.outputPath = local?.outputPath
            if state.comparisonPresets == nil { state.comparisonPresets = [] }; replace(value, in: &state.comparisonPresets!)
        }
    }
}
