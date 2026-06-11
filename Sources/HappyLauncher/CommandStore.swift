import Foundation

enum CommandStoreError: LocalizedError {
    case fileNotFound([String])

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let paths):
            return "未找到 commands.json。已查找：\n" + paths.joined(separator: "\n")
        }
    }
}

struct CommandStore {
    func load() throws -> (commands: [LauncherCommand], path: String) {
        let candidates = candidateConfigURLs()

        guard let configURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw CommandStoreError.fileNotFound(candidates.map(\.path))
        }

        let data = try Data(contentsOf: configURL)
        let config = try JSONDecoder().decode(LauncherConfig.self, from: data)

        return (config.commands, configURL.path)
    }

    func save(commands: [LauncherCommand], to path: String) throws {
        let config = LauncherConfig(commands: commands)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        let data = try encoder.encode(config)
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private func candidateConfigURLs() -> [URL] {
        var urls: [URL] = []
        let fileManager = FileManager.default

        if let envPath = ProcessInfo.processInfo.environment["HAPPY_LAUNCHER_CONFIG"], !envPath.isEmpty {
            urls.append(URL(fileURLWithPath: envPath).standardizedFileURL)
        }

        let currentDirectory = URL(fileURLWithPath: fileManager.currentDirectoryPath)
        urls.append(currentDirectory.appendingPathComponent("commands.json"))

        if let executableURL = Bundle.main.executableURL {
            let executableDirectory = executableURL.deletingLastPathComponent()
            urls.append(executableDirectory.appendingPathComponent("commands.json"))
            urls.append(executableDirectory.deletingLastPathComponent().appendingPathComponent("Resources/commands.json"))
        }

        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }
}
