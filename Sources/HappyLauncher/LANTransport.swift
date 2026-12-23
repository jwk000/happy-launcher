import Foundation
@preconcurrency import Network
@preconcurrency import Security
import CryptoKit

struct LANManifestFile: Codable, Equatable, Sendable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var size: Int64
    var sha256: String
}

struct LANMessage: Codable, Sendable {
    var kind: String
    var request = UUID().uuidString
    var replyTo: String?
    var version: Int?
    var deviceID: String?
    var name: String?
    var port: UInt16?
    var knownPeer: Bool?
    var transferID: String?
    var files: [LANManifestFile]?
    var fileID: String?
    var offset: Int64?
    var bytes: Data?
    var detail: String?
    var retryable: Bool?
    var resumeVersion: Int?
    var cancelledTransfers: [String]?
    var relayRenewal: Bool?
    var continuationID: String?
    var completedID: String?
}

@MainActor
final class LANChannel {
    static let maximumFrame = 262_144
    let id = UUID().uuidString
    let connection: NWConnection
    var fingerprint = ""
    var verificationCode = ""
    var lastActivity = Date()
    var onClose: ((Error) -> Void)?
    private var ready: CheckedContinuation<Void, Error>?
    private var closed: Error?
    private var replies: [String: (CheckedContinuation<LANMessage, Error>, Date)] = [:]

    init(_ connection: NWConnection) { self.connection = connection }
    static func parameters(identity: LANIdentityMaterial, allow: @escaping @MainActor (String) -> Bool) throws -> NWParameters {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, sec_identity_create(try identity.identity())!)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        sec_protocol_options_set_verify_block(security, { _, trust, completion in
            let value = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(value) as? [SecCertificate], let leaf = chain.first else { completion(false); return }
            // Trust is a locally pinned certificate, or a temporary pairing session requiring both users' confirmation.
            SecTrustSetNetworkFetchAllowed(value, false)
            SecTrustSetPolicies(value, SecPolicyCreateBasicX509())
            SecTrustSetAnchorCertificates(value, [leaf] as CFArray)
            SecTrustSetAnchorCertificatesOnly(value, true)
            let valid = SecTrustEvaluateWithError(value, nil)
            let fingerprint = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
            Task { @MainActor in completion(valid && allow(fingerprint)) }
        }, .main)
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true; tcp.keepaliveIdle = 15; tcp.keepaliveInterval = 5; tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: options, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }
    private func connectionFailure(_ error: NWError) -> LANError {
        switch error {
        case .tls where SyncRecovery.canRetry(error): .transient("设备连接已断开。")
        case .tls: .message("TLS 身份校验或协商失败。首次连接请在双方开放配对；已配对设备请核对身份是否发生变化。")
        case .dns: .transient("无法解析设备地址或 Bonjour 服务；可改用 IP 与监听端口。")
        default: .transient("连接不可达：\(error.localizedDescription)。请检查对方是否在线、端口、防火墙与局域网权限。")
        }
    }
    func start() async throws {
        if let closed { throw closed }
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        do {
                            guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { throw LANError.message("TLS 元数据缺失。") }
                            let security = metadata.securityProtocolMetadata
                            var certificates: [Data] = []
                            sec_protocol_metadata_access_peer_certificate_chain(security) { certificate in
                                certificates.append(SecCertificateCopyData(sec_certificate_copy_ref(certificate).takeRetainedValue()) as Data)
                            }
                            guard let leaf = certificates.first else { throw LANError.message("对端未提供设备证书。") }
                            fingerprint = SHA256.hash(data: leaf).map { String(format: "%02x", $0) }.joined()
                            let label = "EXPORTER-HappyLauncher-pair-v1"
                            guard let secret = sec_protocol_metadata_create_secret(security, label.utf8.count, label, 32) else { throw LANError.message("无法生成本次连接校验码。") }
                            let code = SHA256.hash(data: Data(secret as DispatchData)).prefix(6).map { String(format: "%02X", $0) }.joined()
                            verificationCode = stride(from: 0, to: 12, by: 4).map { String(code.dropFirst($0).prefix(4)) }.joined(separator: " ")
                            ready?.resume(); ready = nil
                        } catch { close(error) }
                    case .waiting(let error), .failed(let error): close(connectionFailure(error))
                    case .cancelled: close(closed ?? LANError.transient("连接已断开。"))
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
        }
    }
    func close(_ error: Error = LANError.transient("连接已断开。")) {
        guard closed == nil else { return }
        closed = error; connection.cancel()
        ready?.resume(throwing: error); ready = nil
        let pending = replies; replies.removeAll()
        for (_, pair) in pending { pair.0.resume(throwing: error) }
        onClose?(error)
    }
    func checkTimeout(now: Date, idle: TimeInterval) {
        if now.timeIntervalSince(lastActivity) > idle || replies.values.contains(where: { $0.1 < now }) { close(LANError.transient("连接或请求超时，请确认对方在线后重试。")) }
    }
    func send(_ message: LANMessage) async throws {
        if let closed { throw closed }
        #if TRANSFER_PROBE
        TransferProbe.trace(message)
        #endif
        let data = try JSONEncoder().encode(message)
        guard data.count <= Self.maximumFrame else { throw LANError.message("协议消息超过容量限制。") }
        let size = UInt32(data.count)
        var frame = Data([UInt8((size >> 24) & 255), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)])
        frame.append(data)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        lastActivity = Date()
    }
    func request(_ message: LANMessage, timeout: TimeInterval = 30) async throws -> LANMessage {
        if let closed { throw closed }
        return try await withCheckedThrowingContinuation { continuation in
            replies[message.request] = (continuation, Date().addingTimeInterval(timeout))
            Task { do { try await send(message) } catch { close(error) } }
        }
    }
    func consumeReply(_ message: LANMessage) throws -> Bool {
        guard let id = message.replyTo else { return false }
        guard let pending = replies.removeValue(forKey: id) else { throw LANError.message("收到不属于当前请求的响应。") }
        pending.0.resume(returning: message); return true
    }
    func receive() async throws -> LANMessage {
        let header = try await read(4)
        let size = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard size > 0, size <= Self.maximumFrame else { throw LANError.message("收到无效的协议帧长度。") }
        let body = try await read(Int(size))
        let value = try JSONDecoder().decode(LANMessage.self, from: body)
        guard value.request.count <= 64, (value.replyTo?.count ?? 0) <= 64 else { throw LANError.message("请求标识无效。") }
        return value
    }
    private func read(_ count: Int) async throws -> Data {
        if let closed { throw closed }
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: LANError.transient(complete ? "对端已断开连接。" : "收到不完整的数据。")) }
            }
        }
        lastActivity = Date(); return data
    }
}
