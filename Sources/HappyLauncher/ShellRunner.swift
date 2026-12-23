import Foundation
import Darwin

struct CommandResult: Sendable {
    let exitCode: Int32
    let output: String
    var cancelled = false
    var truncated = false
}

// Each launch owns a process group, so cancellation includes ordinary shell children.
final class ProcessCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var requested = false
    var isCancelled: Bool { lock.withLock { requested } }
    func attach(_ value: pid_t) {
        lock.withLock { pid = value; if requested { kill(-value, SIGTERM) } }
        if isCancelled { scheduleKill(value) }
    }
    func detach() { lock.withLock { pid = nil } }
    func cancel() {
        let value = lock.withLock { requested = true; if let pid { kill(-pid, SIGTERM) }; return pid }
        if let value { scheduleKill(value) }
    }
    private func scheduleKill(_ value: pid_t) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [self] in
            lock.withLock { if pid == value { kill(-value, SIGKILL) } }
        }
    }
}

struct UTF8Chunks {
    private var pending = Data()
    mutating func decode(_ data: Data, final: Bool = false) -> String {
        pending.append(data)
        var end = pending.count
        if !final, !pending.isEmpty {
            let bytes = Array(pending)
            var start = bytes.count - 1
            while start > 0 && bytes[start] & 0xc0 == 0x80 { start -= 1 }
            let lead = bytes[start]
            let expected = lead >= 0xf0 ? 4 : lead >= 0xe0 ? 3 : lead >= 0xc0 ? 2 : 1
            if bytes.count - start < expected { end = start }
        }
        let text = String(decoding: pending.prefix(end), as: UTF8.self)
        pending.removeFirst(end)
        return text
    }
}

enum ProcessRunner {
    static let outputLimit = 1_048_576
    private enum Event: Sendable { case data(Data), exit(Int32, Bool) }
    static func run(executable: String, arguments: [String], directory: String? = nil,
                    environment: [String: String] = [:], inheritEnvironment: Bool = true, cancellation: ProcessCancellation = ProcessCancellation(),
                    onOutput: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> CommandResult {
        guard !([executable] + arguments + [directory ?? ""]).contains(where: { $0.contains("\0") }),
              !environment.contains(where: { $0.key.contains("\0") || $0.key.contains("=") || $0.value.contains("\0") }) else {
            throw WorkspaceError.message("进程参数或环境变量包含无效字符。")
        }
        let stream = AsyncThrowingStream<Event, Error> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard !cancellation.isCancelled else { throw CancellationError() }
                    var descriptors: [Int32] = [0, 0]
                    guard pipe(&descriptors) == 0 else { throw POSIXError(.EIO) }
                    let reader = descriptors[0], writer = descriptors[1]
                    _ = fcntl(reader, F_SETFD, FD_CLOEXEC); _ = fcntl(writer, F_SETFD, FD_CLOEXEC)
                    defer { close(reader) }
                    var actions: posix_spawn_file_actions_t?
                    var attributes: posix_spawnattr_t?
                    posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
                    defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
                    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
                    posix_spawn_file_actions_adddup2(&actions, writer, STDOUT_FILENO)
                    posix_spawn_file_actions_adddup2(&actions, writer, STDERR_FILENO)
                    posix_spawn_file_actions_addclose(&actions, reader)
                    posix_spawn_file_actions_addclose(&actions, writer)
                    if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }
                    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
                    posix_spawnattr_setpgroup(&attributes, 0)
                    var env = inheritEnvironment ? ProcessInfo.processInfo.environment : [:]
                    environment.forEach { env[$0.key] = $0.value }
                    let argv = ([executable] + arguments).map { strdup($0) } + [nil]
                    let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
                    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
                    var pid: pid_t = 0
                    let error = argv.withUnsafeBufferPointer { args in
                        envp.withUnsafeBufferPointer { vars in
                            posix_spawn(&pid, executable, &actions, &attributes, args.baseAddress!, vars.baseAddress!)
                        }
                    }
                    close(writer)
                    guard error == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
                    cancellation.attach(pid)
                    defer { cancellation.detach() }
                    var buffer = [UInt8](repeating: 0, count: 4096), total = 0, truncated = false
                    while true {
                        let count = read(reader, &buffer, buffer.count)
                        if count < 0 && errno == EINTR { continue }
                        if count <= 0 { break }
                        let retained = min(count, max(0, outputLimit - total))
                        if retained > 0 { continuation.yield(.data(Data(buffer.prefix(retained)))) }
                        total += retained
                        if retained < count { truncated = true }
                    }
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                    let code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                    continuation.yield(.exit(code, truncated)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
        }
        let consumer = Task.detached {
            var decoder = UTF8Chunks(), output = "", code: Int32 = 0, truncated = false
            for try await event in stream {
                switch event {
                case .data(let data):
                    let text = decoder.decode(data); output += text; await onOutput(text)
                case .exit(let status, let clipped): code = status; truncated = clipped
                }
            }
            let last = decoder.decode(Data(), final: true); output += last
            if !last.isEmpty { await onOutput(last) }
            if truncated { await onOutput("\n[日志超过 1 MiB，已停止保留后续输出]\n") }
            return CommandResult(exitCode: code, output: output, cancelled: cancellation.isCancelled, truncated: truncated)
        }
        return try await withTaskCancellationHandler { try await consumer.value } onCancel: { cancellation.cancel() }
    }
}

enum ShellRunner {
    static func run(command: LauncherCommand, environment runtimeEnvironment: [String: String] = [:],
                    cancellation: ProcessCancellation = ProcessCancellation(),
                    onOutput: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> CommandResult {
        var environment = command.environment ?? [:]
        runtimeEnvironment.forEach { environment[$0.key] = $0.value }
        return try await ProcessRunner.run(executable: "/bin/zsh", arguments: ["-lc", command.script],
                                           directory: command.workingDirectory, environment: environment,
                                           cancellation: cancellation, onOutput: onOutput)
    }
}

enum WorkflowEvent: Sendable {
    case started(Int, Int, String)
    case output(String)
    case finished(CommandResult)
}

enum WorkflowRunner {
    static func run(command: LauncherCommand, values: [String: String], input: CommandInput,
                    cancellation: ProcessCancellation = ProcessCancellation(),
                    onEvent: @MainActor @Sendable @escaping (WorkflowEvent) -> Void) async throws -> CommandResult {
        try CommandPreparation.validate(command, values: values)
        let steps = command.resolvedKind == .workflow ? (command.steps ?? []) : [WorkflowStep(name: command.name, script: command.script)]
        var result = CommandResult(exitCode: 0, output: "")
        for (index, step) in steps.enumerated() {
            guard !cancellation.isCancelled else { throw CancellationError() }
            await onEvent(.started(index + 1, steps.count, step.name))
            var stepCommand = command; stepCommand.script = step.script
            let environment = CommandPreparation.environment(values: values, input: input, previousOutput: result.output)
            result = try await ShellRunner.run(command: stepCommand, environment: environment, cancellation: cancellation) { text in
                await onEvent(.output(text))
            }
            await onEvent(.finished(result))
            if result.exitCode != 0 || result.cancelled || result.truncated { break }
        }
        return result
    }
}
