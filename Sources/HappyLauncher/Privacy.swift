import AppKit

enum PrivateFile {
    // Create with owner-only permissions before writing the first byte.
    static func write(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".happy-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

enum SensitiveClipboard {
    // Match structured credentials anywhere in copied text. Never log a match or the candidate.
    private static let rules = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"(?<![a-z0-9])(?:glpat-|gloas-|glrt-|github_pat_|gh[pousr]_|sk-(?:proj-|svcacct-)?|xox[baprs]-|hf_|AKIA|ASIA|AIza|npm_|pypi-)[A-Za-z0-9_\-]{12,}"#,
        #"(?<![a-z0-9])eyJ[\w-]{5,}\.[\w-]{4,}\.[\w-]+"#,
        #"\b(?:bearer|basic)\s+[\w.+/=-]{6,}"#,
        #"(?<![a-z0-9_])(?:[a-z0-9_-]{0,64}?(?:password|passwd|pwd|token|secret|api[ _-]?key|access[ _-]?key|private[ _-]?key|authorization|cookie|session[_-]?id|client[_-]?secret|otp|pin|refresh[ _-]?token|access[ _-]?token)|密码|口令|密钥|令牌|验证码)[\"']?\s*(?:[:=：]|\bis\b|是)\s*[\"']?\S+"#,
        #"://[^\s/:@]+:[^\s/@]+@"#,
        #"(?:验证码|动态码|校验码|verification code|one.time code|security code)\D{0,12}\d{4,8}"#,
        #"^\s*(?:\d{4,8}|1[3-9]\d{9}|\d{17}[0-9X]|(?:\d[ -]?){13,19})\s*$"#,
        #"^\s*(?=[A-Za-z0-9+/=_-]{24,256}\s*$)(?=.*[A-Za-z])(?=.*[0-9])[A-Za-z0-9+/=_-]+\s*$"#
    ].map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    static func matches(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return rules.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}

// Export a projection, never a filtered copy of the live workspace. New fields stay private.
struct SharedLayout: Encodable {
    struct Card: Encodable {
        let kind: String
        let size: CardSize
    }
    let format = "HappyLauncher-layout-v1"
    let workspaces: [[Card]]

    @MainActor init(_ state: WorkspaceData, knownKinds: Set<String>) {
        workspaces = state.workspaces.map { space in
            state.cards.filter { $0.workspaceID == space.id }.map {
                Card(kind: knownKinds.contains($0.kind) ? $0.kind : "unknown", size: $0.size)
            }
        }
    }
}

enum Privacy {
    static let mode = "privacy.mode"
    static let denyAudio = "privacy.denyAudio"
    static let denyAI = "privacy.denyAI"
    static let cloudDictation = "privacy.cloudDictation"
    static let disableCopy = "privacy.disableCopy"
    static var privateMode: Bool { VaultPreferences.current.bool(forKey: mode) }
    static var useLocal: Bool { privateMode || VaultPreferences.current.bool(forKey: denyAudio) || !VaultPreferences.current.bool(forKey: cloudDictation) }
    static var autoCopy: Bool { !privateMode && !VaultPreferences.current.bool(forKey: disableCopy) }

    enum Service { case audio, ai, translation }
    static func check(_ service: Service, defaults: UserDefaults = VaultPreferences.current) throws {
        let denied = switch service {
        case .audio: defaults.bool(forKey: denyAudio)
        case .ai: defaults.bool(forKey: denyAI)
        case .translation: false
        }
        guard !defaults.bool(forKey: mode), !denied else {
            throw WorkspaceError.message("已在「隐私与安全」中禁止这项联网请求。")
        }
    }
    @MainActor private static var sessions: [URLSession: Service] = [:]
    @MainActor static func send(_ request: URLRequest, via session: URLSession, service: Service) async throws -> (Data, URLResponse) {
        try check(service)
        try Task.checkCancellation()
        sessions[session] = service
        defer { sessions[session] = nil }
        return try await session.data(for: request)
    }
    @MainActor static func cancel(_ service: Service) {
        for (session, kind) in sessions where kind == service { session.invalidateAndCancel() }
    }
}
