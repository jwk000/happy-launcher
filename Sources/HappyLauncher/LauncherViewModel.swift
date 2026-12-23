import AppKit
import SwiftUI
import Combine

struct CommandOutput {
    let status: String
    let text: String
    let running: Bool
}

@MainActor
final class LauncherViewModel: ObservableObject {
    @Published private(set) var commands: [LauncherCommand] = []
    @Published private(set) var configPath = ""
    @Published var selectedCommand: LauncherCommand? {
        didSet {
            guard selectedCommand?.id != oldValue?.id else {
                return
            }
            loadEditorFields()
        }
    }
    @Published var editingName = "" {
        didSet { saveSelectedCommand() }
    }
    @Published var editingDescription = "" {
        didSet { saveSelectedCommand() }
    }
    @Published var editingScript = "" {
        didSet { saveSelectedCommand() }
    }
    @Published var editingAliases = "" { didSet { saveSelectedCommand() } }
    @Published var editingKind: CommandKind = .shell { didSet { saveSelectedCommand() } }
    @Published var editingParameters: [CommandParameter] = [] { didSet { saveSelectedCommand() } }
    @Published var editingSteps: [WorkflowStep] = [] { didSet { saveSelectedCommand() } }
    @Published var editingURL = "" { didSet { saveSelectedCommand() } }
    @Published var searchText = ""
    @Published var input = CommandInput()
    @Published var pendingCommand: LauncherCommand? {
        didSet { if pendingCommand == nil { pendingCardID = nil } }
    }
    private var pendingCardID: String?
    @Published var runValues: [String: String] = [:]
    @Published var runError = ""
    @Published var focusSearchToken = UUID()

    var filteredCommands: [LauncherCommand] {
        CommandPreparation.search(commands, query: searchText)
    }
    @Published private(set) var isRunning = false
    @Published private(set) var statusText = "读取配置中..."
    @Published private(set) var outputText = ""
    @Published private(set) var lastRunCommandID: String?
    @Published private(set) var outputCardIDs: Set<String> = []
    // Only keep completed runs in memory. Live output comes from the existing stream.
    @Published private var completedOutputs: [String: CommandOutput] = [:]

    func output(for commandID: String) -> CommandOutput? {
        if isRunning, lastRunCommandID == commandID {
            return CommandOutput(status: statusText, text: outputText, running: true)
        }
        return completedOutputs[commandID]
    }

    func showOutput(on cardID: String) { outputCardIDs.insert(cardID) }
    func hideOutput(on cardID: String) { outputCardIDs.remove(cardID) }

    private func finishOutput(for commandID: String) {
        completedOutputs[commandID] = CommandOutput(status: statusText, text: outputText, running: false)
    }

    @Published private(set) var cancellationRequested = false
    private var cancellation: ProcessCancellation?
    func cancelRun() {
        guard isRunning else { return }
        cancellationRequested = true
        statusText = "已发送取消请求，等待进程退出…"
        cancellation?.cancel()
    }
    func appendCommand(_ command: LauncherCommand) {
        guard !configPath.isEmpty else { return }
        commands.append(command); selectedCommand = command; searchText = ""
        saveCommands(status: "已添加仓库命令")
    }
    private func appendOutput(_ text: String) {
        outputText += text
        if outputText.utf8.count > ProcessRunner.outputLimit {
            outputText = "[仅显示最近日志]\n" + String(outputText.suffix(250_000))
        }
    }
    private let workspaceStore: WorkspaceStore
    private var workspaceObserver: AnyCancellable?
    private var isLoadingEditorFields = false

    init(store: WorkspaceStore) {
        workspaceStore = store
        if !store.isReadOnly && store.data.syncedCommands == nil {
            store.update { $0.syncedCommands = BuiltinCommands.initial }
            store.flush()
        }
        reload()
        workspaceObserver = store.$data.sink { [weak self] data in
            guard let self, let values = data.syncedCommands, commands != values else { return }
            let selected = selectedCommand?.id
            commands = values; selectedCommand = values.first { $0.id == selected } ?? values.first
            loadEditorFields()
        }
    }

    func reload() {
        guard !isRunning else { return }
        guard !workspaceStore.isReadOnly, let values = workspaceStore.data.syncedCommands else {
            statusText = "加密数据库不可用"
            outputText = workspaceStore.errorMessage
            return
        }
        configPath = workspaceStore.vault?.url.path ?? ""
        commands = values
        selectedCommand = values.first
        loadEditorFields()
        statusText = "已读取 \(values.count) 条命令"
    }

    func createCommand() {
        guard !configPath.isEmpty else {
            statusText = "请先修复配置读取错误并重新读取，避免覆盖原有数据。"
            return
        }
        let command = LauncherCommand(
            id: UUID().uuidString,
            name: uniqueCommandName(),
            description: "",
            script: "echo Hello HappyLauncher",
            workingDirectory: nil,
            environment: nil
        )

        commands.append(command)
        searchText = ""
        selectedCommand = command
        saveCommands(status: "已新建命令")
    }

    private func saveSelectedCommand() {
        guard !isLoadingEditorFields,
              var selectedCommand,
              let index = commands.firstIndex(where: { $0.id == selectedCommand.id }) else {
            return
        }

        let trimmedName = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedCommand.name = trimmedName.isEmpty ? "未命名命令" : trimmedName
        selectedCommand.description = editingDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedCommand.script = editingScript
        selectedCommand.aliases = editingAliases.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }).map(String.init)
        selectedCommand.kind = editingKind
        selectedCommand.parameters = editingParameters.map { parameter in
            var parameter = parameter
            if parameter.type == .password { parameter.defaultValue = "" }
            return parameter
        }
        selectedCommand.steps = editingSteps
        selectedCommand.urlTemplate = editingURL

        commands[index] = selectedCommand
        self.selectedCommand = selectedCommand
        saveCommands(status: "已自动保存")
    }

    func moveCommands(from source: IndexSet, to destination: Int) {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        commands.move(fromOffsets: source, toOffset: destination)
        saveCommands(status: "已保存命令顺序")
    }

    func deleteCommand(_ command: LauncherCommand) {
        guard !isRunning, let index = commands.firstIndex(where: { $0.id == command.id }) else {
            return
        }

        commands.remove(at: index)
        completedOutputs[command.id] = nil

        if selectedCommand?.id == command.id {
            selectedCommand = commands.isEmpty ? nil : commands[min(index, commands.count - 1)]
        }

        saveCommands(status: "已删除命令")
    }

    func runSelectedCommand() {
        guard let selectedCommand else {
            return
        }

        run(command: selectedCommand)
    }

    func needsRunForm(_ command: LauncherCommand) -> Bool {
        !(command.parameters ?? []).isEmpty || !input.isEmpty || command.resolvedKind == .quicklink
    }

    func run(command: LauncherCommand, fromCard cardID: String? = nil) {
        guard !isRunning else { return }
        selectedCommand = command
        runValues = [:]
        for parameter in command.parameters ?? [] {
            runValues[parameter.name] = parameter.type == .password ? "" : parameter.defaultValue
        }
        runError = ""
        if needsRunForm(command) {
            pendingCardID = cardID
            pendingCommand = command
        } else {
            execute(command: command, values: [:], input: input, cardID: cardID)
        }
    }

    func submitPendingCommand() {
        guard let command = pendingCommand else { return }
        execute(command: command, values: runValues, input: input, cardID: pendingCardID)
    }

    func runSearchResult() {
        guard let command = filteredCommands.first(where: { $0.id == selectedCommand?.id }) ?? filteredCommands.first else { return }
        run(command: command)
    }

    func receive(_ newInput: CommandInput) {
        input = newInput
        searchText = ""
        statusText = "已接收选中内容，请选择要执行的命令"
        focusSearchToken = UUID()
    }

    private func execute(command: LauncherCommand, values: [String: String], input: CommandInput, cardID: String?) {
        guard !isRunning else { return }
        let store = workspaceStore
        if store.data.syncState?.foreignCommands.contains(command.id) == true {
            let digest = SyncCodec.hash((try? SyncCodec.encode(command)) ?? Data())
            if store.data.syncState?.executionApprovals[command.id] != digest {
                let alert = NSAlert(); alert.messageText = "确认在本机执行同步命令？"
                alert.informativeText = "\(command.name)\n工作目录：\(command.workingDirectory ?? "未绑定，使用默认目录")\n\n" + (command.resolvedKind == .workflow ? (command.steps ?? []).map(\.script).joined(separator: "\n\n") : command.script) + "\n\n请先检查完整命令、环境和本机路径。授权仅对当前内容有效。"
                alert.addButton(withTitle: "确认当前内容并执行"); alert.addButton(withTitle: "取消并检查")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                store.update { $0.syncState?.executionApprovals[command.id] = digest }
                guard store.flush() else { runError = "无法保存本机执行授权。"; return }
            }
        }
        let url: URL?
        do {
            try CommandPreparation.validate(command, values: values)
            guard !input.text.contains("\0"), !input.files.contains(where: { $0.contains("\0") }) else {
                throw CommandValidationError(message: "输入内容不能包含空字符。")
            }
            url = command.resolvedKind == .quicklink
                ? try CommandPreparation.quicklink(command.urlTemplate ?? "", values: values, input: input) : nil
        } catch {
            runError = error.localizedDescription
            statusText = error.localizedDescription
            return
        }
        pendingCommand = nil
        runValues = [:]
        lastRunCommandID = command.id
        if let cardID { showOutput(on: cardID) }

        if let url {
            let opened = NSWorkspace.shared.open(url)
            statusText = opened ? "已打开：\(command.name)" : "无法打开网址，请检查默认浏览器"
            outputText = statusText
            finishOutput(for: command.id)
            return
        }

        isRunning = true
        cancellationRequested = false
        let cancellation = ProcessCancellation()
        self.cancellation = cancellation
        statusText = "正在执行：\(command.name)"
        outputText = ""

        Task {
            do {
                let result = try await WorkflowRunner.run(command: command, values: values, input: input, cancellation: cancellation) { event in
                    switch event {
                    case .started(let index, let total, let name):
                        self.statusText = "正在执行 \(index)/\(total)：\(name)"
                        self.appendOutput("\n—— \(index)/\(total) · \(name) ——\n")
                    case .output(let text): self.appendOutput(text)
                    case .finished(let result):
                        self.appendOutput("\n进程退出码：\(result.exitCode)\n")
                    }
                }
                statusText = result.cancelled ? "已取消，进程已退出" : result.truncated ? "日志超限，已停止后续步骤" : result.exitCode == 0 ? "执行完成" : "执行失败，已停止后续步骤：退出码 \(result.exitCode)"
            } catch {
                outputText += error.localizedDescription
                statusText = cancellation.isCancelled ? "已取消，进程已退出" : "执行失败"
            }

            self.cancellation = nil
            finishOutput(for: command.id)
            isRunning = false
        }
    }

    private func loadEditorFields() {
        isLoadingEditorFields = true
        defer { isLoadingEditorFields = false }
        editingName = selectedCommand?.name ?? ""
        editingDescription = selectedCommand?.description ?? ""
        editingScript = selectedCommand?.script ?? ""
        editingAliases = (selectedCommand?.aliases ?? []).joined(separator: ", ")
        editingKind = selectedCommand?.resolvedKind ?? .shell
        editingParameters = selectedCommand?.parameters ?? []
        editingSteps = selectedCommand?.steps ?? []
        editingURL = selectedCommand?.urlTemplate ?? ""
    }

    private func saveCommands(status: String) {
        do {
            guard !workspaceStore.isReadOnly else { throw WorkspaceError.message("工作空间只读，命令未保存。") }
            workspaceStore.update { $0.syncedCommands = commands }
            guard workspaceStore.flush() else { throw WorkspaceError.message(workspaceStore.errorMessage) }
            statusText = status
        } catch {
            statusText = "保存失败"
            outputText = error.localizedDescription
        }
    }

    private func uniqueCommandName() -> String {
        let baseName = "新建命令"
        var candidate = baseName
        var index = 2
        let names = Set(commands.map(\.name))

        while names.contains(candidate) {
            candidate = "\(baseName) \(index)"
            index += 1
        }

        return candidate
    }
}
