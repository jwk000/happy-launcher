import Foundation
@preconcurrency import Network
@preconcurrency import Security

// An outer, server-authenticated TLS connection carries the existing peer-to-peer TLS stream.
// The relay can route ciphertext but never receives either device's private key.
@MainActor
final class RelayBridge {
    let peer: String
    var onFailure: ((Error) -> Void)?
    var onClose: (() -> Void)?
    var onStatus: ((String) -> Void)?
    private var connections: [NWConnection] = []
    private var listener: NWListener?
    private var timeout: Task<Void, Never>?
    private var stopped = false
    // The deployed relay closes both pipes at 30 minutes. Rotate at an ACK boundary
    // before that, leaving time for the current in-flight chunk to finish.
    static let defaultRenewalInterval: Duration = .seconds(1740)
    var renewalInterval: Duration = RelayBridge.defaultRenewalInterval
    private var renewalDeadline: ContinuousClock.Instant?
    var renewalDue: Bool { renewalDeadline.map { ContinuousClock.now >= $0 } ?? false }
    init(peer: String) { self.peer = peer }
    func stop() { guard !stopped else { return }; stopped = true; onClose?(); timeout?.cancel(); listener?.cancel(); connections.forEach { $0.cancel() }; connections.removeAll(); onStatus?("中转已断开") }
    private func fail(_ error: Error) { guard !stopped else { return }; stop(); onFailure?(error) }
    func start(url text: String, fingerprint: String, token: String, localID: String, localPort: UInt16, connect: @escaping @MainActor @Sendable (UInt16) -> Void) async throws {
        guard let url = URL(string: text), let host = url.host, let port = url.port, port > 0, port <= 65535,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/",
              token.utf8.count >= 32, token.utf8.count <= 256,
              url.scheme == "tls" || (url.scheme == "tcp" && host == "127.0.0.1") else { throw LANError.message("中转地址需为 tls://主机:端口；令牌至少 32 字节。明文外层仅允许本机测试。") }
        let tls = url.scheme == "tls" ? NWProtocolTLS.Options() : nil
        if !fingerprint.isEmpty {
            guard fingerprint.count == 64, fingerprint.allSatisfy({ $0.isHexDigit }) else { throw LANError.message("服务器证书指纹应为 64 位 SHA-256。") }
            if let tls {
                sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, completion in
                    let value = sec_trust_copy_ref(trust).takeRetainedValue()
                    guard let chain = SecTrustCopyCertificateChain(value) as? [SecCertificate], let leaf = chain.first,
                          SyncCodec.hash(SecCertificateCopyData(leaf) as Data) == fingerprint.lowercased() else { completion(false); return }
                    SecTrustSetNetworkFetchAllowed(value, false); SecTrustSetPolicies(value, SecPolicyCreateBasicX509())
                    SecTrustSetAnchorCertificates(value, [leaf] as CFArray); SecTrustSetAnchorCertificatesOnly(value, true)
                    completion(SecTrustEvaluateWithError(value, nil))
                }, .main)
            }
        }
        if let tls { sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12) }
        let outer = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        connections.append(outer)
        timeout = Task { [weak self] in try? await Task.sleep(for: .seconds(135)); if !Task.isCancelled { self?.fail(LANError.transient("等待另一端中转连接超时；配置仍保留在本机。")) } }
        do {
            onStatus?("正在连接中转服务器…")
            try await Self.ready(outer)
            guard !stopped else { throw CancellationError() }
            let client = localID < peer
            let room = SyncCodec.hash(Data([localID, peer].sorted().joined(separator: ":").utf8))
            let header = try JSONSerialization.data(withJSONObject: ["version": 1, "room": room, "role": client ? "client" : "server", "token": token], options: [.sortedKeys])
            try await Self.write(outer, data: header + Data([10]))
            onStatus?("等待另一端上线并开启同一中转；服务器不缓存配置。")
            let response = try await Self.read(outer, minimum: 1, maximum: 1)
            if response == Data([2]) { throw LANError.message("中转令牌或协议被拒绝，请修正后重试。") }
            guard response == Data([1]), !stopped else { throw LANError.transient("中转繁忙、房间已占用或等待超时。") }
            renewalDeadline = ContinuousClock.now.advanced(by: renewalInterval)
            let local: NWConnection
            if client {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                let listener = try NWListener(using: parameters); self.listener = listener
                local = try await withCheckedThrowingContinuation { continuation in
                    var resumed = false
                    listener.newConnectionHandler = { connection in Task { @MainActor in
                        guard !resumed else { connection.cancel(); return }
                        resumed = true; continuation.resume(returning: connection); listener.cancel()
                    } }
                    listener.stateUpdateHandler = { state in Task { @MainActor in
                        if case .ready = state, let port = listener.port { connect(port.rawValue) }
                        if case .failed(let error) = state, !resumed { resumed = true; continuation.resume(throwing: error) }
                        if case .cancelled = state, !resumed { resumed = true; continuation.resume(throwing: LANError.cancelled) }
                    } }
                    listener.start(queue: .main)
                }
            } else { local = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: localPort)!, using: .tcp) }
            guard !stopped else { local.cancel(); throw CancellationError() }
            connections.append(local); try await Self.ready(local)
            guard !stopped else { throw CancellationError() }
            timeout?.cancel()
            timeout = Task { [weak self] in try? await Task.sleep(for: .seconds(1800)); if !Task.isCancelled { self?.fail(LANError.transient("中转会话到期，正在恢复连接。")) } }
            onStatus?("中转通道已建立 · 正在验证对端设备身份")
            Task { [weak self] in await self?.pump(outer, to: local) }
            Task { [weak self] in await self?.pump(local, to: outer) }
        } catch { stop(); throw error }
    }
    private func pump(_ from: NWConnection, to: NWConnection) async {
        do { while !stopped { let bytes = try await Self.read(from, minimum: 1, maximum: 65536); try await Self.write(to, data: bytes) } }
        catch { fail(error) }
    }
    static func ready(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var done = false
            connection.stateUpdateHandler = { state in Task { @MainActor in
                guard !done else { return }
                switch state {
                case .ready: done = true; continuation.resume()
                case .failed(let error), .waiting(let error): done = true; continuation.resume(throwing: error)
                case .cancelled: done = true; continuation.resume(throwing: LANError.cancelled)
                default: break
                }
            } }
            connection.start(queue: .main)
        }
    }
    static func read(_ connection: NWConnection, minimum: Int, maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: LANError.transient("中转连接已关闭。")) }
            }
        }
    }
    static func write(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
enum RelayCredential {
    static func readOrSave(_ token: String, account: String) throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "HappyLauncher.Relay.v1", kSecAttrAccount as String: account]
        if !token.isEmpty {
            guard token.utf8.count >= 32, token.utf8.count <= 256 else { throw LANError.message("中转令牌长度需为 32–256 字节。") }
            let update = [kSecValueData as String: Data(token.utf8)]
            let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var entry = query; entry.merge(update) { _, new in new }; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw LANError.message("保存中转令牌失败。") }
            } else if status != errSecSuccess { throw LANError.message("更新中转令牌失败。") }
            return token
        }
        var lookup = query; lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw LANError.message("请填写中转令牌；令牌仅保存在本机钥匙串。") }
        return value
    }
}
