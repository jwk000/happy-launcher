import Foundation

struct CommandResult {
    let exitCode: Int32
    let output: String
}

enum ShellRunner {
    static func run(command: LauncherCommand) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()

                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", command.script]
                process.standardOutput = pipe
                process.standardError = pipe

                if let workingDirectory = command.workingDirectory, !workingDirectory.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
                }

                var environment = ProcessInfo.processInfo.environment
                command.environment?.forEach { key, value in
                    environment[key] = value
                }
                process.environment = environment

                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()

                    let output = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(returning: CommandResult(exitCode: process.terminationStatus, output: output))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
