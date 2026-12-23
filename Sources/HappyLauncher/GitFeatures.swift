import AppKit

struct GitRepository: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var resource: FileReference
}
struct GitHistoryEntry: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var repositoryID: String
    var path: String
    var action: String
    var branch: String
    var createdAt = Date()
    var output: String
    var result: String
}
struct GitSnapshot: Equatable, Sendable {
    var branch = ""
    var head = ""
    var upstream = ""
    var ahead = 0
    var behind = 0
    var changed = 0
    var conflicts = 0
    var branches: [String] = []
    var operation: String?
    var refreshedAt = Date()
    var detached: Bool { branch == "(detached)" }
    var summary: String { "\(detached ? "游离 HEAD" : branch) · \(changed) 项修改 · ↑\(ahead) ↓\(behind)" }
    static func parse(_ text: String) throws -> GitSnapshot {
        var state = GitSnapshot(), skip = false
        for part in text.split(separator: "\0", omittingEmptySubsequences: true) {
            if skip { skip = false; continue }
            let line = String(part)
            if line.hasPrefix("# branch.oid ") { state.head = String(line.dropFirst(13)) }
            else if line.hasPrefix("# branch.head ") { state.branch = String(line.dropFirst(14)) }
            else if line.hasPrefix("# branch.upstream ") { state.upstream = String(line.dropFirst(18)) }
            else if line.hasPrefix("# branch.ab ") {
                let fields = line.split(separator: " ")
                guard fields.count == 4, let ahead = Int(fields[2].dropFirst()), let behind = Int(fields[3].dropFirst()) else { throw WorkspaceError.message("无法解析 Git 上游状态。") }
                state.ahead = ahead; state.behind = behind
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") || line.hasPrefix("u ") || line.hasPrefix("? ") {
                state.changed += 1
                if line.hasPrefix("u ") { state.conflicts += 1 }
                if line.hasPrefix("2 ") { skip = true }
            } else if !line.hasPrefix("# ") && !line.hasPrefix("! ") { throw WorkspaceError.message("无法解析 Git 状态，请在终端检查。") }
        }
        guard !state.head.isEmpty, !state.branch.isEmpty else { throw WorkspaceError.message("Git 状态缺少分支信息。") }
        return state
    }
    func validateMutation(update: Bool) throws {
        guard changed == 0, conflicts == 0 else { throw WorkspaceError.message("存在未提交修改或冲突，请先处理；不会自动 stash 或丢弃修改。") }
        guard operation == nil else { throw WorkspaceError.message("仓库正在进行 \(operation!)，请先完成或中止该操作。") }
        guard !detached, head != "(initial)" else { throw WorkspaceError.message("当前为游离 HEAD 或尚无提交，请先在终端处理。") }
        if update {
            guard !upstream.isEmpty else { throw WorkspaceError.message("当前分支没有 upstream，请先配置上游。") }
            guard ahead == 0 || behind == 0 else { throw WorkspaceError.message("分支已经分叉，不能仅快进更新；不会自动 rebase 或 reset。") }
        }
    }
    func samePlan(as other: GitSnapshot) -> Bool { head == other.head && branch == other.branch && upstream == other.upstream }
}

enum GitClient {
    static func run(_ arguments: [String], path: String, cancellation: ProcessCancellation = ProcessCancellation(),
                    onOutput: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> CommandResult {
        // Arguments never pass through a shell; disable interactive prompts in background jobs.
        try await ProcessRunner.run(executable: "/usr/bin/git", arguments: ["--no-pager", "-c", "color.ui=false", "-C", path] + arguments,
                                    environment: ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_SSH_COMMAND": "ssh -o BatchMode=yes"],
                                    cancellation: cancellation, onOutput: onOutput)
    }
    static func checked(_ arguments: [String], path: String, cancellation: ProcessCancellation = ProcessCancellation(),
                        onOutput: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> String {
        let result = try await run(arguments, path: path, cancellation: cancellation, onOutput: onOutput)
        if result.cancelled { throw CancellationError() }
        guard result.exitCode == 0, !result.truncated else { throw WorkspaceError.message(result.truncated ? "Git 输出超过容量限制，请在终端查看。" : (result.output.isEmpty ? "Git 操作失败（\(result.exitCode)）。" : result.output)) }
        return result.output
    }
    static func root(_ path: String) async throws -> String {
        let root = try await checked(["rev-parse", "--show-toplevel"], path: path)
        return root.hasSuffix("\n") ? String(root.dropLast()) : root
    }
    static func status(_ path: String, cancellation: ProcessCancellation = ProcessCancellation()) async throws -> GitSnapshot {
        var state = try GitSnapshot.parse(await checked(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"], path: path, cancellation: cancellation))
        let branches = try await checked(["for-each-ref", "--format=%(refname:short)", "refs/heads/"], path: path, cancellation: cancellation)
        state.branches = branches.split(separator: "\n").map(String.init)
        let gitDir = try await checked(["rev-parse", "--absolute-git-dir"], path: path, cancellation: cancellation).trimmingCharacters(in: .newlines)
        for name in ["MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG"] {
            if FileManager.default.fileExists(atPath: URL(fileURLWithPath: gitDir).appendingPathComponent(name).path) { state.operation = name; break }
        }
        return state
    }
    static func update(_ path: String, expected: GitSnapshot, cancellation: ProcessCancellation,
                       onOutput: @escaping @Sendable (String) async -> Void) async throws {
        let before = try await status(path, cancellation: cancellation)
        guard before.samePlan(as: expected) else { throw WorkspaceError.message("分支或 HEAD 已变化，请刷新后重新确认。") }
        try before.validateMutation(update: true)
        _ = try await checked(["fetch", "--all"], path: path, cancellation: cancellation, onOutput: onOutput)
        let after = try await status(path, cancellation: cancellation)
        guard after.samePlan(as: before) else { throw WorkspaceError.message("获取更新期间分支已变化，已停止合并。") }
        try after.validateMutation(update: true)
        let oid = try await checked(["rev-parse", "--verify", "@{upstream}^{commit}"], path: path, cancellation: cancellation).trimmingCharacters(in: .newlines)
        _ = try await checked(["merge", "--ff-only", "--no-edit", oid], path: path, cancellation: cancellation, onOutput: onOutput)
    }
    static func switchBranch(_ branch: String, path: String, expected: GitSnapshot, cancellation: ProcessCancellation,
                             onOutput: @escaping @Sendable (String) async -> Void) async throws {
        let current = try await status(path, cancellation: cancellation)
        guard current.samePlan(as: expected), current.branches.contains(branch), !branch.hasPrefix("-") else {
            throw WorkspaceError.message("分支列表或当前 HEAD 已变化，请刷新后重新选择。")
        }
        try current.validateMutation(update: false)
        _ = try await checked(["switch", "--no-guess", branch], path: path, cancellation: cancellation, onOutput: onOutput)
    }
}

@MainActor
final class GitController: ObservableObject {
    @Published var selection: String?
    @Published var snapshots: [String: GitSnapshot] = [:]
    @Published var errors: [String: String] = [:]
    @Published var busy = false
    @Published var cancelling = false
    @Published var activeID: String?
    @Published var output = ""
    @Published var notice = ""
    @Published var page = "状态与操作"
    @Published var selectedBranch = ""
    let store: WorkspaceStore
    private var cancellation: ProcessCancellation?
    init(store: WorkspaceStore) { self.store = store }
    var repositories: [GitRepository] { store.data.repositories ?? [] }
    var selected: GitRepository? { repositories.first { $0.id == selection } }
    var history: [GitHistoryEntry] { store.data.gitHistory ?? [] }
    func path(_ repository: GitRepository) throws -> String { try repository.resource.resolvedURL().path }
    func chooseRepository(replacing id: String? = nil) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            Task {
                do { try await add(url, replacing: id) } catch { notice = error.localizedDescription }
            }
        }
    }
    func add(_ url: URL, replacing id: String? = nil) async throws {
        guard !store.isReadOnly else { throw WorkspaceError.message("工作空间为只读。") }
        let root = URL(fileURLWithPath: try await GitClient.root(url.path))
        if id == nil, let existing = repositories.first(where: { (try? $0.resource.resolvedURL()).map { BeyondCompare.sameFile($0, root) } ?? false }) { selection = existing.id; return }
        let entry = GitRepository(id: id ?? UUID().uuidString, title: root.lastPathComponent, resource: try FileReference(url: root))
        store.update { data in
            if data.repositories == nil { data.repositories = [] }
            if let i = data.repositories?.firstIndex(where: { $0.id == entry.id }) { data.repositories?[i] = entry }
            else { data.repositories?.append(entry) }
        }
        selection = entry.id; await refresh(entry)
    }
    func refresh(_ repository: GitRepository) async {
        do { snapshots[repository.id] = try await GitClient.status(path(repository)); errors[repository.id] = nil }
        catch { snapshots[repository.id] = nil; errors[repository.id] = error.localizedDescription }
    }
    func cancel() { cancelling = true; notice = "已请求取消，等待 Git 进程退出…"; cancellation?.cancel() }
    func remove(_ repository: GitRepository) {
        guard !busy else { return }
        store.update { $0.repositories?.removeAll { $0.id == repository.id } }; snapshots[repository.id] = nil; selection = nil
    }
    func perform(_ action: String, repository: GitRepository, branch: String? = nil) {
        guard !busy, !store.isReadOnly else { return }
        busy = true; cancelling = false; activeID = repository.id; output = ""; notice = "正在检查仓库…"
        let token = ProcessCancellation(); cancellation = token
        Task {
            var history = GitHistoryEntry(repositoryID: repository.id, path: repository.resource.location, action: action, branch: "", output: "", result: "失败")
            var record = true
            defer { busy = false; cancelling = false; activeID = nil; cancellation = nil }
            do {
                let path = try path(repository)
                // A moved binding must still identify this worktree root, not silently its parent repository.
                let actual = try await GitClient.root(path)
                guard BeyondCompare.sameFile(URL(fileURLWithPath: actual), URL(fileURLWithPath: path)) else { throw WorkspaceError.message("路径已不再是原 worktree 根目录，请重新绑定。") }
                let expected = try await GitClient.status(path, cancellation: token)
                history.path = path; history.branch = expected.branch
                snapshots[repository.id] = expected
                if action != "查看差异" {
                    if action != "获取更新" { try expected.validateMutation(update: action == "仅快进更新") }
                    let alert = NSAlert(); alert.messageText = action
                    alert.informativeText = "仓库：\(path)\n分支：\(expected.branch)\n上游：\(expected.upstream.isEmpty ? "未设置" : expected.upstream)\n目标：\(branch ?? expected.upstream)\n\n不会自动 stash、rebase、reset 或强制覆盖。"
                    alert.addButton(withTitle: "执行"); alert.addButton(withTitle: "取消")
                    if alert.runModal() != .alertFirstButtonReturn { record = false; return }
                }
                notice = "正在执行：\(action)"
                let logger: @Sendable (String) async -> Void = { [weak self] text in await self?.append(text) }
                switch action {
                case "获取更新": _ = try await GitClient.checked(["fetch", "--all"], path: path, cancellation: token, onOutput: logger)
                case "仅快进更新": try await GitClient.update(path, expected: expected, cancellation: token, onOutput: logger)
                case "切换分支": try await GitClient.switchBranch(branch ?? "", path: path, expected: expected, cancellation: token, onOutput: logger)
                default:
                    append("—— 未暂存差异 ——\n")
                    _ = try await GitClient.checked(["diff", "--no-ext-diff", "--no-textconv", "--"], path: path, cancellation: token, onOutput: logger)
                    append("\n—— 已暂存差异 ——\n")
                    _ = try await GitClient.checked(["diff", "--cached", "--no-ext-diff", "--no-textconv", "--"], path: path, cancellation: token, onOutput: logger)
                    append("\n未跟踪文件不包含在 diff 中，请通过工作区状态检查。\n")
                }
                history.result = "完成"; notice = "\(action)完成"
            } catch {
                history.result = token.isCancelled ? "已取消" : "失败"
                append("\n\(token.isCancelled ? "进程已取消；已完成的 Git 操作不会自动回滚。" : error.localizedDescription)\n")
                notice = history.result
            }
            if record {
                history.output = output
                store.update { data in
                    if data.gitHistory == nil { data.gitHistory = [] }
                    data.gitHistory?.insert(history, at: 0)
                    data.gitHistory = Array((data.gitHistory ?? []).prefix(100))
                }
            }
            await refresh(repository)
        }
    }
    private func append(_ text: String) {
        let scrubbed = text.replacingOccurrences(of: #"(https?://)[^/\s@]+@"#, with: "$1***@", options: .regularExpression)
        output += scrubbed
        if output.utf8.count > 262_144 { output = "[仅保留最近日志]\n" + String(output.suffix(60_000)) }
    }
}
