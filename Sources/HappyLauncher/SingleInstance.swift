import AppKit
import Darwin

struct LaunchVersion: Comparable, CustomStringConvertible {
    let version: String
    let build: String
    private let components: [Int]

    init?(version: String, build: String) {
        func numbers(_ value: String) -> [Int]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return nil }
            var result = [0, 0, 0]
            for (index, part) in parts.enumerated() {
                guard part.allSatisfy(\.isNumber), let number = Int(part) else { return nil }
                result[index] = number
            }
            return result
        }
        guard let release = numbers(version), let revision = numbers(build) else { return nil }
        self.version = version
        self.build = build
        components = release + revision
    }

    init?(bundle: Bundle) {
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        self.init(version: version, build: build)
    }

    var description: String { "v\(version) (\(build))" }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.components == rhs.components }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.components.lexicographicallyPrecedes(rhs.components) }
}

@MainActor
final class SingleInstance {
    private let id: String
    private let version: LaunchVersion
    private let lock: FileHandle
    private var observer: NSKeyValueObservation?
    private var handlingLegacy = Set<pid_t>()

    private struct Owner: Codable {
        let pid: pid_t
        let version: String
        let build: String
    }

    private init(id: String, version: LaunchVersion, lock: FileHandle) {
        self.id = id
        self.version = version
        self.lock = lock
    }

    // Acquire before creating LauncherModel. Keeping the descriptor open for the lifetime
    // of the process also covers simultaneous launches and a crash during startup.
    static func start() -> SingleInstance? {
        guard Bundle.main.bundleURL.pathExtension == "app", let id = Bundle.main.bundleIdentifier else { return nil }
        do {
            guard let version = LaunchVersion(bundle: .main) else { throw WorkspaceError.message("无法识别当前应用版本。") }
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true).appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = open(directory.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw WorkspaceError.message("无法打开应用实例锁。") }
            let instance = SingleInstance(id: id, version: version, lock: FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            try instance.claim()
            instance.observeLegacyLaunches()
            return instance
        } catch {
            inform(error.localizedDescription)
            exit(0)
        }
    }

    private func claim() throws {
        let deadline = Date().addingTimeInterval(8)
        var requested = Set<pid_t>()
        while flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw WorkspaceError.message("无法检查正在运行的实例。") }
            // The owner may still be writing its record. Use the running version even
            // if an update has replaced Info.plist at the same path.
            try lock.seek(toOffset: 0)
            if let data = try lock.read(upToCount: 1024), let owner = try? JSONDecoder().decode(Owner.self, from: data),
               owner.pid != getpid(), let app = NSRunningApplication(processIdentifier: owner.pid), app.bundleIdentifier == id,
               !app.isTerminated, let running = LaunchVersion(version: owner.version, build: owner.build) {
                guard version > running else { throw WorkspaceError.message(Self.duplicateMessage(running: running, attempted: version)) }
                if app.isFinishedLaunching, requested.insert(owner.pid).inserted { try requestExit(app, version: running) }
            }
            try waitForExit(until: deadline)
        }
        let data = try JSONEncoder().encode(Owner(pid: getpid(), version: version.version, build: version.build))
        try lock.truncate(atOffset: 0)
        try lock.seek(toOffset: 0)
        try lock.write(contentsOf: data)

        // Releases predating the lock may already be running. Check all versions
        // before asking any of them to exit.
        let legacy = try NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
            .compactMap { app -> (NSRunningApplication, LaunchVersion)? in
                guard let other = try legacyVersion(app) else { return nil }
                return (app, other)
            }
        if let latest = legacy.map(\.1).max(), latest >= version {
            throw WorkspaceError.message(Self.duplicateMessage(running: latest, attempted: version))
        }
        for (app, old) in legacy {
            while !app.isFinishedLaunching && !app.isTerminated { try waitForExit(until: deadline) }
            try requestExit(app, version: old)
        }
        while legacy.contains(where: { !$0.0.isTerminated }) { try waitForExit(until: deadline) }
    }

    private func legacyVersion(_ app: NSRunningApplication) throws -> LaunchVersion? {
        guard let url = app.bundleURL, let bundle = Bundle(url: url), bundle.bundleIdentifier == id else {
            throw WorkspaceError.message("无法确认已运行的 HappyLauncher 版本，请先手动退出它。")
        }
        if bundle.object(forInfoDictionaryKey: "HappyLauncherSingleInstance") as? Bool == true { return nil }
        guard let other = LaunchVersion(bundle: bundle) else {
            throw WorkspaceError.message("无法识别已运行的 HappyLauncher 版本，请先手动退出它。")
        }
        return other
    }

    private func requestExit(_ app: NSRunningApplication, version: LaunchVersion) throws {
        guard !app.isTerminated else { return }
        guard app.terminate() else { throw WorkspaceError.message("无法退出 HappyLauncher \(version)，请先手动退出它。") }
    }

    private func waitForExit(until deadline: Date) throws {
        guard Date() < deadline else {
            throw WorkspaceError.message("原实例尚未退出，请先完成运行中的任务并保存内容，再打开新版。")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    private func observeLegacyLaunches() {
        // LSUIElement menu bar apps may not emit didLaunchApplicationNotification.
        observer = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self, id] _, change in
            for app in change.newValue ?? [] where app.bundleIdentifier == id && app.processIdentifier != getpid() {
                Task { @MainActor [weak self] in
                    await self?.handleLegacyLaunch(app)
                }
            }
        }
    }

    private func handleLegacyLaunch(_ app: NSRunningApplication) async {
        let pid = app.processIdentifier
        guard !app.isTerminated, let other = try? legacyVersion(app), other <= version,
              handlingLegacy.insert(pid).inserted else { return }
        defer { handlingLegacy.remove(pid) }
        // A newly listed menu bar process cannot accept quit events until AppKit starts.
        for _ in 0..<80 {
            if app.isFinishedLaunching || app.isTerminated { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !app.isTerminated else { return }
        do {
            try requestExit(app, version: other)
            for _ in 0..<80 {
                if app.isTerminated { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let message = Self.duplicateMessage(running: version, attempted: other)
            Self.inform(app.isTerminated ? message : message + "\n旧版尚未退出，请先在旧版中完成任务并退出。")
        } catch { Self.inform(error.localizedDescription) }
    }

    static func duplicateMessage(running: LaunchVersion, attempted: LaunchVersion) -> String {
        let kind = running == attempted ? "相同版本" : "更高版本"
        return "已打开\(kind) HappyLauncher \(running)，不能重复打开。\n本次打开的版本为 \(attempted)。"
    }

    static func inform(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "HappyLauncher 无法重复打开"
        alert.informativeText = message
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}
