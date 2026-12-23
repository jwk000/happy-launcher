import Foundation

/// Use Codex's dictation service only. No thread, prompt or agent turn is created.
enum CodexTranscription {
    private static let loginError = WorkspaceError.message("请用 ChatGPT 账号登录 Codex，然后重试。")

    static func transcribe(_ audio: Data) async throws -> String {
        try Privacy.check(.audio)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 90
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        for refresh in [false, true] {
            try Task.checkCancellation()
            let token = try await accessToken(refresh: refresh)
            try Task.checkCancellation()
            let request = makeRequest(audio: audio, token: token)
            let (data, response) = try await Privacy.send(request, via: session, service: .audio)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && !refresh { continue }
            return try transcript(data, status: status)
        }
        throw loginError
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func makeRequest(audio: Data, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/transcribe")!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8)
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }

    static func transcript(_ data: Data, status: Int) throws -> String {
        switch status {
        case 200: break
        case 401: throw loginError
        case 403: throw WorkspaceError.message("无法访问 Codex 语音服务，请检查登录状态和网络。")
        case 429: throw WorkspaceError.message("Codex 请求过多，请稍后重试。")
        default: throw WorkspaceError.message("Codex 转写失败（HTTP \(status)），请稍后重试。")
        }
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw WorkspaceError.message("无法读取 Codex 返回的转写结果。")
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw WorkspaceError.message("没有识别到语音，请靠近麦克风重新录音。") }
        return text
    }

    // Ask the installed CLI for the current session over private pipes. Never read
    // auth.json, pass credentials in argv, log replies or persist the token.
    private static func accessToken(refresh: Bool) async throws -> String {
        let paths = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
        ]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw WorkspaceError.message("未找到 Codex，请安装 Codex 并用 ChatGPT 账号登录。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        process.environment = env
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            if process.isRunning { process.terminate() }
        }
        defer {
            timeout.cancel()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        let messages = """
        {"method":"initialize","id":1,"params":{"clientInfo":{"name":"happy_launcher","title":"HappyLauncher","version":"1.0"}}}
        {"method":"initialized"}
        {"method":"getAuthStatus","id":2,"params":{"includeToken":true,"refreshToken":\(refresh)}}

        """
        try input.fileHandleForWriting.write(contentsOf: Data(messages.utf8))
        for try await line in output.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            guard let reply = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  reply["id"] as? Int == 2 else { continue }
            guard let result = reply["result"] as? [String: Any], result["authMethod"] as? String == "chatgpt",
                  let token = result["authToken"] as? String, !token.isEmpty else { throw loginError }
            return token
        }
        throw WorkspaceError.message("Codex 未响应，请检查 Codex 是否正常运行。")
    }
}
