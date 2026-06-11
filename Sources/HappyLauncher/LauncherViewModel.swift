import Foundation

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
    @Published var editingName = ""
    @Published var editingDescription = ""
    @Published var editingScript = ""
    @Published private(set) var isRunning = false
    @Published private(set) var statusText = "读取配置中..."
    @Published private(set) var outputText = ""

    private let commandStore = CommandStore()
    init() {
        reload()
    }

    func reload() {
        do {
            let result = try commandStore.load()
            commands = result.commands
            configPath = result.path
            selectedCommand = result.commands.first
            loadEditorFields()
            statusText = "已读取 \(result.commands.count) 条命令"
            outputText = ""
        } catch {
            commands = []
            configPath = ""
            selectedCommand = nil
            loadEditorFields()
            statusText = "配置读取失败"
            outputText = error.localizedDescription
        }
    }

    func createCommand() {
        let command = LauncherCommand(
            id: UUID().uuidString,
            name: uniqueCommandName(),
            description: "",
            script: "echo Hello HappyLauncher",
            workingDirectory: nil,
            environment: nil
        )

        commands.append(command)
        selectedCommand = command
        saveCommands(status: "已新建命令")
    }

    func saveSelectedCommand() {
        guard var selectedCommand, let index = commands.firstIndex(where: { $0.id == selectedCommand.id }) else {
            return
        }

        let trimmedName = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedCommand.name = trimmedName.isEmpty ? "未命名命令" : trimmedName
        selectedCommand.description = editingDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedCommand.script = editingScript

        commands[index] = selectedCommand
        self.selectedCommand = selectedCommand
        saveCommands(status: "已保存命令")
    }

    func deleteSelectedCommand() {
        guard let selectedCommand, let index = commands.firstIndex(where: { $0.id == selectedCommand.id }) else {
            return
        }

        commands.remove(at: index)

        if commands.isEmpty {
            self.selectedCommand = nil
        } else {
            let nextIndex = min(index, commands.count - 1)
            self.selectedCommand = commands[nextIndex]
        }

        saveCommands(status: "已删除命令")
    }

    func runSelectedCommand() {
        guard let selectedCommand else {
            return
        }

        run(command: selectedCommand)
    }

    func run(command: LauncherCommand) {
        guard !isRunning else {
            return
        }

        isRunning = true
        statusText = "正在执行：\(command.name)"
        outputText = "$ \(command.script)\n\n"

        Task {
            do {
                let result = try await ShellRunner.run(command: command)
                outputText += result.output.isEmpty ? "(无输出)\n" : result.output
                outputText += "\n\n进程退出码：\(result.exitCode)"
                statusText = result.exitCode == 0 ? "执行完成" : "执行失败：退出码 \(result.exitCode)"
            } catch {
                outputText += error.localizedDescription
                statusText = "执行失败"
            }

            isRunning = false
        }
    }

    private func loadEditorFields() {
        editingName = selectedCommand?.name ?? ""
        editingDescription = selectedCommand?.description ?? ""
        editingScript = selectedCommand?.script ?? ""
    }

    private func saveCommands(status: String) {
        do {
            try commandStore.save(commands: commands, to: writableConfigPath())
            statusText = status
        } catch {
            statusText = "保存失败"
            outputText = error.localizedDescription
        }
    }

    private func writableConfigPath() -> String {
        if !configPath.isEmpty {
            return configPath
        }

        let path = FileManager.default.currentDirectoryPath + "/commands.json"
        configPath = path
        return path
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
