import AppKit
@preconcurrency import Network
import CryptoKit
import Darwin

struct LANAddress: Codable, Equatable, Sendable {
    var host: String?
    var port: UInt16 = 53319
    var service: String?
    var domain = "local."
    var label: String { host.map { "\($0):\(port)" } ?? (service ?? "未知地址") }
    var endpoint: NWEndpoint {
        if let host { return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!) }
        return .service(name: service ?? "", type: DeviceController.serviceType, domain: domain, interface: nil)
    }
    static func manual(host: String, port: String) throws -> LANAddress {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 253, !value.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
              let number = UInt16(port), number > 0 else { throw LANError.message("请输入 IP / 主机名和 1–65535 的端口，不要填写网址。") }
        return LANAddress(host: value, port: number)
    }
}
struct LANDevice: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var address: LANAddress
    var trusted = true
    var lastConnected: Date?
}
struct LANSettings: Codable, Equatable {
    var enabled = false
    var name = Host.current().localizedName ?? "我的 Mac"
    var port: UInt16 = 53319
    var receiveDirectory: String?
}
enum LANTransferState: String, Codable, CaseIterable {
    case preparing = "准备文件", waiting = "等待接收", transferring = "传输中", verifying = "校验中"
    case paused = "已暂停", completed = "完成", failed = "失败", cancelled = "已取消", rejected = "已拒绝"
    var terminal: Bool { [.paused, .completed, .failed, .cancelled, .rejected].contains(self) }
}
struct LANTransferRecord: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var deviceID: String
    var deviceName: String
    var outgoing: Bool
    var createdAt = Date()
    var finishedAt: Date?
    var startedAt: Date?
    var state: LANTransferState = .preparing
    var files: [LANManifestFile] = []
    var sources: [FileReference] = []
    var receivedPaths: [String] = []
    var completedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var detail = ""
    var stagingPath: String?
    var publication: LANPublication?
    var supportsResume: Bool?
    var handoffID: UUID?
    var resumedAt: Int64?
    var canResume: Bool { supportsResume == true && (state == .paused || state == .failed) && !files.isEmpty }
    var activeOrResumable: Bool { !state.terminal || canResume }
    var phase: String {
        if canResume { return state == .paused ? "已暂停" : "待续传" }
        if state == .transferring && (resumedAt ?? 0) > 0 { return "续传中" }
        return state.rawValue
    }
    var partial: URL? {
        guard !outgoing, let stagingPath, UUID(uuidString: id) != nil else { return nil }
        let url = URL(fileURLWithPath: stagingPath)
        return url.lastPathComponent == ".HappyLauncher-\(id).partial" ? url : nil
    }
    var progress: Double { totalBytes == 0 ? (state == .completed ? 1 : 0) : min(1, Double(completedBytes) / Double(totalBytes)) }
    var speed: Double { Double(max(0, completedBytes - (resumedAt ?? 0))) / max(1, (finishedAt ?? Date()).timeIntervalSince(startedAt ?? createdAt)) }
}
struct LANConnectionRecord: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var deviceID: String?
    var name: String
    var address: LANAddress
    var date = Date()
    var result: String
}
struct LANNearbyDevice: Identifiable {
    var id: String
    var name: String
    var address: LANAddress
    var compatible: Bool
}
struct LANPairRequest: Identifiable {
    var id: String
    var name: String
    var fingerprint: String
    var code: String
    var expires: Date
    var accepted = false
}
struct LANReceiveRequest: Identifiable {
    var id: String
    var sessionID: String
    var message: LANMessage
}

private final class LANRuntimeLease {
    private let descriptor: Int32
    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let opened = open(directory.appendingPathComponent("lan-runtime.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard opened >= 0 else { throw LANError.message("无法创建局域网服务锁。") }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            close(opened)
            throw LANError.message("此数据目录已有局域网服务在运行，请先退出另一个 HappyLauncher。")
        }
        descriptor = opened
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

@MainActor private final class LANSession {
    let channel: LANChannel
    var address: LANAddress
    let expectedID: String?
    var peerID: String?
    var peerName = "设备"
    var hello = false
    var supportsResume = false
    var renewsRelay = false
    var automaticID: String?
    var sendingDigest: String?
    var matchingPull: String?
    var localAccepted = false
    var remoteAccepted = false
    var sentReady = false
    var ready = false
    var transferID: String?
    var stopRequested: LANTransferState?
    var resumeOnConnect: String?
    var sink: LANIncomingBatch?
    var worker: Task<Void, Never>?
    var failure: Error?
    let createdAt = Date()
    init(channel: LANChannel, address: LANAddress, expectedID: String?) {
        self.channel = channel; self.address = address; self.expectedID = expectedID
    }
}

@MainActor
final class DeviceController: ObservableObject {
    nonisolated static let serviceType = "_happy-launch._tcp"
    let store: WorkspaceStore
    let dataDirectory: URL
    @Published var enabled = false
    @Published var starting = false
    @Published var listenPort: UInt16 = 0
    @Published var localID = ""
    @Published var localAddresses: [String] = []
    @Published var notice = "局域网功能尚未开启。"
    @Published var nearby: [LANNearbyDevice] = []
    @Published var connected: Set<String> = []
    @Published var pairingUntil: Date?
    @Published var pairRequests: [LANPairRequest] = []
    @Published var receiveRequests: [LANReceiveRequest] = []
    @Published var jobs: [String: LANTransferRecord] = [:]
    @Published var selection: String?
    @Published var page = "附近设备"
    var handoffFolder: URL?
    @Published var composerDeviceID: String? {
        didSet {
            if composerDeviceID == nil, let folder = handoffFolder {
                handoffFolder = nil
                let inUse = jobs.values.contains { job in
                    job.activeOrResumable && job.sources.contains { URL(fileURLWithPath:$0.location).deletingLastPathComponent().path == folder.path }
                }
                if !inUse { HandoffDraft.discard(folder) }
                draftFiles = []
            }
        }
    }
    @Published var draftFiles: [FileReference] = []
    var onAttention: (() -> Void)?
    private var lease: LANRuntimeLease?
    private var identity: LANIdentityMaterial?
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var watchdog: Task<Void, Never>?
    private var sessions: [String: LANSession] = [:]
    private var unknownAttempts = 0
    private var generation = 0
    var devices: [LANDevice] { store.data.devices ?? [] }
    var settings: LANSettings { store.data.lanSettings ?? LANSettings() }
    var history: [LANTransferRecord] { store.data.transferHistory ?? [] }
    var connections: [LANConnectionRecord] { store.data.connectionHistory ?? [] }
    var hasActiveTransfers: Bool { jobs.values.contains { !$0.state.terminal } }
    var tasks: [LANTransferRecord] { jobs.values.sorted { $0.createdAt > $1.createdAt } }
    func currentTransfer(for peer: String? = nil) -> LANTransferRecord? {
        let matches = tasks.filter { peer == nil || $0.deviceID == peer }
        return matches.first { !$0.state.terminal } ?? matches.first { $0.canResume }
    }
    var relayPeers: Set<String> = []
    var relayRenewalDue: ((String) -> Bool)?
    // Never persist unattended consent. Only the same two live, trusted endpoints
    // can continue a previously accepted relay transfer without another prompt.
    @Published private(set) var relayContinuations: [String: String] = [:]

    func isRenewing(_ record: LANTransferRecord) -> Bool {
        relayContinuations[record.deviceID] == record.id
    }

    func transferPhase(_ record: LANTransferRecord) -> String {
        isRenewing(record) ? "中转重连中" : record.phase
    }

    private func allowsRelayContinuation(_ peer: String) -> Bool {
        enabled && devices.contains { $0.id == peer && $0.trusted } &&
        store.data.syncState?.profiles.contains {
            $0.id == peer && !$0.paused && $0.relayEnabled == true && $0.automaticRecovery != false
        } == true
    }

    func stopRelayContinuation(_ peer: String) {
        relayContinuations[peer] = nil
        for session in sessions.values where session.peerID == peer {
            session.renewsRelay = false
            session.automaticID = nil
        }
    }

    private func shouldContinue(_ session: LANSession, job: LANTransferRecord, error: Error) -> Bool {
        session.renewsRelay && session.stopRequested == nil && SyncRecovery.canRetry(error)
            && allowsRelayContinuation(job.deviceID) && job.supportsResume == true
            && (job.state == .transferring || job.state == .verifying || session.automaticID == job.id)
            && (job.outgoing || job.partial != nil)
    }

    var syncConnectionClosed: ((String, Error) -> Void)?
    var receiveSync: ((Data, String) throws -> String)?
    var makeSync: ((String) throws -> Data)?
    var allowSync: ((String) -> Bool)?
    @Published var syncSending: Set<String> = []
    @Published var syncProgress: [String: SyncTransferProgress] = [:]
    @Published var syncReceiving: [String: SyncTransferProgress] = [:]
    private var syncBuffers: [String: SyncCheckpoint] = [:]
    func discardSyncCheckpoint(_ peer: String) {
        syncProgress[peer] = nil
        syncReceiving[peer] = nil
        try? VaultRecord(SyncCheckpoint.url(dataDirectory, peer: peer)).remove()
    }
    var hasActiveSync: Bool { !syncSending.isEmpty || !syncBuffers.isEmpty }
    func sendConfiguration(_ data: Data, to peer: String, progress: @escaping (Double) -> Void = { _ in }) async throws -> String {
        guard data.count <= SyncCodec.maximumBatch, let session = sessions.values.first(where: { $0.peerID == peer && $0.ready }), !syncSending.contains(peer) else { throw LANError.transient("同步连接不可用或已有发送任务。") }
        try authenticated(session)
        let channel = session.channel, id = UUID().uuidString
        let digest = SyncCodec.hash(data)
        var delivered = false
        session.sendingDigest = digest
        syncSending.insert(peer)
        defer {
            session.sendingDigest = nil
            syncSending.remove(peer)
            if let request = session.matchingPull {
                session.matchingPull = nil
                let reply = delivered ? LANMessage(kind: "syncAck", replyTo: request)
                    : LANMessage(kind: "syncError", replyTo: request, detail: "同步未获确认，请重试。", retryable: true)
                Task { try? await channel.send(reply) }
            }
        }
        func checked(_ message: LANMessage) async throws -> LANMessage {
            try Task.checkCancellation()
            let reply = try await channel.request(message)
            try Task.checkCancellation()
            if let failure = session.failure { throw failure }
            guard reply.kind == "syncAck", reply.transferID == id else { throw reply.retryable == true ? LANError.transient(reply.detail ?? "对端繁忙。") : LANError.message(reply.detail ?? "对端拒绝配置同步。") }
            return reply
        }
        let begin = try await checked(LANMessage(kind: "syncBegin", transferID: id, offset: Int64(data.count), detail: digest))
        var start = 0
        if session.supportsResume {
            guard let position = begin.offset, position >= 0, position <= data.count else { throw LANError.message("配置续传位置无效。") }
            start = Int(position)
            if start > 0, begin.detail != SyncCodec.hash(data.prefix(start)) {
                // A damaged cache is never used as the base of a different snapshot.
                let reset = try await checked(LANMessage(kind: "syncReset", transferID: id))
                guard reset.offset == 0 else { throw LANError.message("配置续传校验失败。") }
                start = 0
            }
        }
        var status = SyncTransferProgress(outgoing: true, total: data.count, resumedAt: start, confirmed: start)
        syncProgress[peer] = status
        if start > 0 { progress(status.fraction) }
        for offset in stride(from: start, to: data.count, by: 100_000) {
            let end = min(offset + 100_000, data.count)
            let ack = try await checked(LANMessage(kind: "syncData", transferID: id, offset: Int64(offset), bytes: data.subdata(in: offset..<end)))
            guard !session.supportsResume || ack.offset == Int64(end) else { throw LANError.message("配置块确认位置无效。") }
            status.confirmed = end
            syncProgress[peer] = status
            progress(status.fraction)
        }
        let result = try await checked(LANMessage(kind: "syncEnd", transferID: id))
        delivered = true
        status.complete = true
        syncProgress[peer] = status
        return result.detail ?? "已持久接收，等待审核。"
    }
    func requestConfiguration(from peer: String) async throws {
        guard let session = sessions.values.first(where: { $0.peerID == peer && $0.ready }) else { throw LANError.transient("设备未连接。") }
        try authenticated(session)
        let reply = try await session.channel.request(LANMessage(kind: "syncPull"), timeout: 120)
        guard reply.kind == "syncAck" else { throw reply.retryable == true ? LANError.transient(reply.detail ?? "对端繁忙。") : LANError.message(reply.detail ?? "对端未启用同步。") }
    }
    private func hasReceipt(_ peer: String, digest: String, size: Int) -> Bool {
        guard let state = store.data.syncState, let receipt = state.receipts?[peer],
              let profile = state.profiles.first(where: { $0.id == peer }) else { return false }
        return receipt.digest == digest && receipt.size == size && state.receivedBatchIDs.contains(receipt.batch)
            && receipt.kinds.isSubset(of: profile.receiveKinds)
    }

    private func handleSync(_ message: LANMessage, session: LANSession) async throws {
        try authenticated(session)
        let channel = session.channel, peer = session.peerID!
        do {
            guard allowSync?(peer) == true else { throw LANError.message("接收端未启用此设备的配置同步。") }
            let url = SyncCheckpoint.url(dataDirectory, peer: peer)
            var proof: String?
            switch message.kind {
            case "syncBegin":
                guard syncBuffers[channel.id] == nil, let id = message.transferID, UUID(uuidString: id) != nil,
                      let size = message.offset, size > 0, size <= SyncCodec.maximumBatch,
                      let hash = message.detail, hash.utf8.count == 64, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                    throw LANError.message("同步批次声明无效或已有接收。")
                }
                let committed = session.supportsResume && hasReceipt(peer, digest: hash, size: Int(size))
                let buffer = try SyncCheckpoint(id: id, size: Int(size), digest: hash, committed: committed, url: session.supportsResume ? url : nil)
                syncBuffers[channel.id] = buffer
                proof = buffer.proof
                syncReceiving[peer] = SyncTransferProgress(outgoing: false, total: buffer.size, resumedAt: buffer.confirmed, confirmed: buffer.confirmed)
            case "syncReset":
                guard session.supportsResume, let old = syncBuffers[channel.id], old.id == message.transferID, !old.committed else {
                    throw LANError.message("没有可重置的配置批次。")
                }
                try VaultRecord(url).remove()
                syncBuffers[channel.id] = try SyncCheckpoint(id: old.id, size: old.size, digest: old.digest, committed: false, url: url)
                syncReceiving[peer] = SyncTransferProgress(outgoing: false, total: old.size, resumedAt: 0, confirmed: 0)
            case "syncData":
                guard let buffer = syncBuffers[channel.id], buffer.id == message.transferID, let offset = message.offset,
                      offset == buffer.confirmed, let bytes = message.bytes else { throw LANError.message("同步块偏移或大小无效。") }
                try buffer.append(bytes)
                syncReceiving[peer]?.confirmed = buffer.confirmed
            case "syncEnd":
                guard let buffer = syncBuffers.removeValue(forKey: channel.id), buffer.id == message.transferID,
                      buffer.confirmed == buffer.size, buffer.proof == buffer.digest, let receiveSync else {
                    throw LANError.message("同步批次未收齐或摘要不匹配。")
                }
                let result: String
                if buffer.committed {
                    guard hasReceipt(peer, digest: buffer.digest, size: buffer.size) else { throw LANError.message("接收范围或批次已变更，请重新对账。") }
                    result = "该批次已持久接收，无需重传。"
                } else {
                    result = try receiveSync(buffer.bytes, peer)
                }
                try? VaultRecord(url).remove()
                syncReceiving[peer]?.complete = true
                try await channel.send(LANMessage(kind: "syncAck", replyTo: message.request, transferID: message.transferID, detail: result)); return
            case "syncPull":
                guard let makeSync else { throw LANError.message("此客户端不支持配置同步。") }
                let data = try makeSync(peer)
                // Both devices may ask for the same snapshot while a send is in flight.
                // Tie the pull to its final ACK, without blocking the TLS receive loop.
                if let digest = session.sendingDigest, session.matchingPull == nil, digest == SyncCodec.hash(data) {
                    session.matchingPull = message.request
                    return
                }
                guard !syncSending.contains(peer) else { throw LANError.transient("对端正在发送，请稍后对账。") }
                Task {
                    do {
                        _ = try await sendConfiguration(data, to: peer)
                        try await channel.send(LANMessage(kind: "syncAck", replyTo: message.request))
                    } catch {
                        notice = "配置回传失败：" + error.localizedDescription
                        try? await channel.send(LANMessage(kind: "syncError", replyTo: message.request, detail: error.localizedDescription, retryable: SyncRecovery.canRetry(error)))
                    }
                }; return
            default: throw LANError.message("不支持的同步协议。")
            }
            try await channel.send(LANMessage(kind: "syncAck", replyTo: message.request, transferID: message.transferID,
                                              offset: syncBuffers[channel.id].map { Int64($0.confirmed) }, detail: proof))
        } catch {
            if message.kind != "syncPull" { syncBuffers.removeValue(forKey: channel.id) }
            if session.failure == nil && message.kind != "syncPull" {
                syncReceiving[peer] = nil
                if message.kind == "syncEnd" { try? VaultRecord(SyncCheckpoint.url(dataDirectory, peer: peer)).remove() }
            }
            try await channel.send(LANMessage(kind: "syncError", replyTo: message.request, transferID: message.transferID, detail: error.localizedDescription, retryable: SyncRecovery.canRetry(error)))
        }
    }
    var pairingOpen: Bool { pairingUntil.map { $0 > Date() } ?? false }

    init(store: WorkspaceStore, directory: URL = AppPaths.dataDirectory, identity: LANIdentityMaterial? = nil) {
        self.store = store; self.dataDirectory = directory; self.identity = identity
    }
    private func recoverInterruptedTransfers(generation run: Int) async throws {
        for var record in history where record.activeOrResumable {
            if let marker = record.publication, let staging = record.partial {
                let files = record.files
                let paths = await Task.detached {
                    try? marker.recover(staging: staging, manifest: files)
                }.value
                guard run == generation else { throw CancellationError() }
                if let paths {
                    record.receivedPaths = paths
                    record.stagingPath = nil
                    record.publication = nil
                    record.state = .completed
                    record.finishedAt = Date()
                    record.completedBytes = record.totalBytes
                    record.detail = "重启后已核对完整接收目录并恢复完成记录。"
                    saveRecord(record)
                    guard store.flush() else { throw LANError.message("无法保存已恢复的接收记录。") }
                    jobs[record.id] = record
                    continue
                }
            }
            if !record.state.terminal {
                record.state = .failed
                record.finishedAt = Date()
                if record.canResume {
                    record.detail = "上次运行中断，续传时将核对接收端进度。"
                } else {
                    if let url = record.partial { try? FileManager.default.removeItem(at: url) }
                    record.stagingPath = nil
                    record.detail = "上次运行中断，请重新发送。"
                }
                saveRecord(record)
            }
            if record.canResume { jobs[record.id] = record }
        }
    }
    func start(port: UInt16? = nil, advertise: Bool = true) async throws {
        guard !Privacy.privateMode else { throw LANError.message("隐私模式已暂停文件传输和设备同步。") }
        guard !enabled, !starting, !store.isReadOnly else { return }
        starting = true; generation += 1; let run = generation
        defer { starting = false }
        do {
            lease = try LANRuntimeLease(directory: dataDirectory)
            try await recoverInterruptedTransfers(generation: run)
            try? FileManager.default.removeItem(at: dataDirectory.appendingPathComponent("transfer-cache"))
            if identity == nil {
                let account = SHA256.hash(data: Data(dataDirectory.path.utf8)).map { String(format: "%02x", $0) }.joined()
                identity = try await LANIdentityVault.loadOrCreate(account: account)
            }
            guard run == generation, let identity else { throw CancellationError() }
            localID = identity.fingerprint
            localAddresses = Self.interfaceAddresses()
            let parameters = try LANChannel.parameters(identity: identity) { [weak self] fingerprint in self?.allow(fingerprint) ?? false }
            let service = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port ?? settings.port) ?? .any)
            listener = service; enabled = true
            if advertise {
                service.service = NWListener.Service(name: String(localID.prefix(40)), type: Self.serviceType,
                    txtRecord: NWTXTRecord(["name": String(settings.name.prefix(80)), "v": "1", "id": localID]))
            }
            service.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var resumed = false
                service.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard generation == run else {
                            if !resumed { resumed = true; continuation.resume(throwing: CancellationError()) }
                            return
                        }
                        switch state {
                        case .ready:
                            listenPort = listener?.port?.rawValue ?? 0
                            if !resumed { resumed = true; continuation.resume() }
                        case .failed(let error):
                            notice = "监听失败：\(error.localizedDescription)。请检查端口或系统局域网权限。"
                            if !resumed { resumed = true; continuation.resume(throwing: error) } else { stop() }
                        case .cancelled:
                            if !resumed { resumed = true; continuation.resume(throwing: CancellationError()) }
                        default: break
                        }
                    }
                }
                service.start(queue: .main)
            }
            guard run == generation else { throw CancellationError() }
            store.update { if $0.lanSettings == nil { $0.lanSettings = settings }; $0.lanSettings?.enabled = true }
            if advertise { refreshDiscovery() }
            notice = "已开启 · 端口 \(listenPort) · 接收文件始终需要确认"
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { break }
                    tick()
                }
            }
        } catch { stop(persist: false); notice = error.localizedDescription; throw error }
    }
    func stop(persist: Bool = true) {
        generation += 1; enabled = false; listenPort = 0
        watchdog?.cancel(); watchdog = nil; browser?.cancel(); browser = nil; listener?.cancel(); listener = nil
        pairingUntil = nil; nearby = []; relayContinuations.removeAll()
        for session in Array(sessions.values) { session.channel.close(LANError.cancelled) }
        lease = nil
        if persist { store.update { $0.lanSettings?.enabled = false } }
    }
    func beginPairing() {
        guard enabled else { notice = "请先开启局域网功能。"; return }
        pairingUntil = Date().addingTimeInterval(300); unknownAttempts = 0
        notice = "已允许新设备配对 5 分钟；请在另一端连接，并核对双方相同的校验码。"
    }
    var receiveDirectory: URL {
        if let path = settings.receiveDirectory { return URL(fileURLWithPath: path) }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
    }
    func endPairing() {
        pairingUntil = nil
        for request in pairRequests { sessions[request.id]?.channel.close(LANError.rejected) }
        notice = "已停止接受新配对；已配对设备仍可连接。"
    }
    private func allow(_ fingerprint: String) -> Bool {
        guard enabled, fingerprint != localID else { return false }
        if devices.contains(where: { $0.id == fingerprint && $0.trusted }) { return true }
        guard pairingOpen, unknownAttempts < 5 else { return false }
        unknownAttempts += 1; return true
    }
    func refreshAfterNetworkChange() {
        guard enabled else { return }
        localAddresses = Self.interfaceAddresses()
        if browser != nil { nearby = []; refreshDiscovery() }
    }
    func refreshDiscovery() {
        guard enabled else { return }
        browser?.cancel()
        let value = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .tcp)
        browser = value
        value.browseResultsChangedHandler = { [weak self, weak value] results, _ in
            Task { @MainActor [weak self, weak value] in
                guard let self, let value, browser === value, enabled else { return }
                nearby = results.compactMap { result in
                    guard case .service(let name, let type, let domain, _) = result.endpoint,
                          type == Self.serviceType, name != String(localID.prefix(40)) else { return nil }
                    var title = name, id = name, compatible = false
                    if case .bonjour(let txt) = result.metadata {
                        if case .string(let value) = txt.getEntry(for: "name") { title = String(value.prefix(80)) }
                        if case .string(let value) = txt.getEntry(for: "id"), value.count == 64 { id = value }
                        if case .string(let value) = txt.getEntry(for: "v") { compatible = value == "1" }
                    }
                    return LANNearbyDevice(id: id, name: title, address: LANAddress(service: name, domain: domain), compatible: compatible)
                }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
            }
        }
        value.stateUpdateHandler = { [weak self, weak value] state in
            Task { @MainActor [weak self, weak value] in
                guard let self, let value, browser === value, enabled else { return }
                if case .waiting(let error) = state { self.notice = "发现等待中：\(error.localizedDescription)。可检查系统局域网权限，或使用手动地址连接。" }
                if case .failed(let error) = state { self.notice = "发现失败：\(error.localizedDescription)。仍可手动连接。" }
            }
        }
        value.start(queue: .main)
    }
    func connect(_ address: LANAddress, expectedID: String? = nil, pairing: Bool = false, resumeID: String? = nil) {
        guard enabled, let identity else { notice = "请先开启局域网功能。"; return }
        guard sessions.count < 8 else {
            notice = "连接数量已达上限，请先断开其他连接。"
            if let expectedID { syncConnectionClosed?(expectedID, LANError.transient(notice)) }
            return
        }
        if let expectedID, connected.contains(expectedID) { selection = expectedID; notice = "设备已连接。"; return }
        if pairing { beginPairing() }
        do {
            let parameters = try LANChannel.parameters(identity: identity) { [weak self] fingerprint in
                if let expectedID, fingerprint != expectedID { return false }
                return self?.allow(fingerprint) ?? false
            }
            launch(NWConnection(to: address.endpoint, using: parameters), address: address, expectedID: expectedID, resumeID: resumeID)
        } catch {
            notice = error.localizedDescription
            if let expectedID { syncConnectionClosed?(expectedID, error) }
        }
    }
    func connectDevice(_ device: LANDevice) {
        let address = nearby.first { $0.id == device.id }?.address ?? device.address
        connect(address, expectedID: device.id, pairing: !device.trusted)
    }
    private func accept(_ connection: NWConnection) {
        guard enabled, sessions.count < 8 else { connection.cancel(); return }
        var address = LANAddress()
        if case .hostPort(let host, _) = connection.endpoint { address.host = "\(host)" }
        launch(connection, address: address, expectedID: nil)
    }
    private func launch(_ connection: NWConnection, address: LANAddress, expectedID: String?, resumeID: String? = nil) {
        let channel = LANChannel(connection)
        // Each connection has one owner for pending responses and the receive loop.
        let actual = LANSession(channel: channel, address: address, expectedID: expectedID)
        actual.resumeOnConnect = resumeID
        sessions[channel.id] = actual
        channel.onClose = { [weak self, weak actual] error in if let actual { self?.closed(actual, error: error) } }
        notice = "正在连接 \(address.label)…"
        Task { [weak self] in
            guard let self else { return }
            do {
                try await channel.start()
                try await channel.send(LANMessage(kind: "hello", version: 1, deviceID: localID, name: String(settings.name.prefix(80)), port: listenPort, knownPeer: devices.contains { $0.id == channel.fingerprint && $0.trusted }, resumeVersion: 1))
                while enabled { try await handle(try await channel.receive(), session: actual) }
            } catch { channel.close(error) }
        }
    }
    private func handle(_ message: LANMessage, session: LANSession) async throws {
        let channel = session.channel
        if try channel.consumeReply(message) { return }
        if message.kind == "hello" {
            guard !session.hello, message.version == 1, message.deviceID == channel.fingerprint,
                  let id = message.deviceID, id != localID, let name = message.name, !name.isEmpty, name.count <= 80,
                  let port = message.port, port > 0, message.knownPeer != nil, session.expectedID == nil || session.expectedID == id else { throw LANError.message("协议版本或设备身份不匹配。") }
            guard !sessions.values.contains(where: { $0 !== session && $0.peerID == id && $0.ready }) else { throw LANError.message("此设备已经有连接。") }
            session.supportsResume = message.resumeVersion == 1
            session.hello = true; session.peerID = id; session.peerName = name; session.address.port = port
            if session.address.host == nil { session.address.service = String(id.prefix(40)) }
            if message.knownPeer == true, devices.contains(where: { $0.id == id && $0.trusted }) { try await ready(session) }
            else {
                guard pairingOpen else { throw LANError.message("配对窗口已关闭，请重新开启配对。") }
                pairRequests.append(LANPairRequest(id: channel.id, name: name, fingerprint: id, code: channel.verificationCode, expires: Date().addingTimeInterval(120)))
                notice = "请在两台设备核对相同的连接校验码。"; onAttention?()
            }
            return
        }
        guard session.hello else { throw LANError.message("尚未完成设备身份交换。") }
        switch message.kind {
        case "pairAccept":
            guard !session.ready, pairRequests.contains(where: { $0.id == channel.id }), !session.remoteAccepted else { throw LANError.message("无效的配对确认。") }
            session.remoteAccepted = true; try await commitPair(session)
        case "pairReject": throw LANError.rejected
        case "ready":
            guard !session.ready, session.sentReady, let id = session.peerID, devices.contains(where: { $0.id == id && $0.trusted }) else { throw LANError.message("对端尚未完成配对。") }
            // Apply offline cancellations before an explicit reconnect can re-offer a paused job.
            if session.supportsResume, let cancelled = message.cancelledTransfers {
                guard cancelled.count <= 200 else { throw LANError.message("取消任务清单超限。") }
                for transfer in cancelled {
                    if let job = jobs[transfer], job.canResume, job.deviceID == id { discardTransfer(job) }
                }
            }
            session.renewsRelay = session.supportsResume && message.relayRenewal == true
                && relayPeers.contains(id) && allowsRelayContinuation(id)
            session.ready = true; connected.insert(id); selection = id
            store.update { data in
                if let i = data.devices?.firstIndex(where: { $0.id == id }) { data.devices?[i].lastConnected = Date(); if !relayPeers.contains(id) { data.devices?[i].address = session.address } }
            }
            recordConnection(session, result: "已连接")
            notice = "已连接 \(session.peerName) · TLS 1.3 身份已验证"
            if let pending = relayContinuations[id], let job = jobs[pending], job.state == .failed {
                let matches = message.continuationID == pending || (job.outgoing && message.completedID == pending)
                if session.renewsRelay && matches {
                    session.automaticID = pending
                    if job.outgoing { _ = sendFiles(job.sources, to: id, resuming: job, automatic: true) }
                } else {
                    // A peer may have paused, restarted, revoked permission or changed routes.
                    relayContinuations[id] = nil
                }
            }
            if let transfer = session.resumeOnConnect, let record = jobs[transfer], record.canResume, record.deviceID == id {
                session.resumeOnConnect = nil
                retry(record)
            }
        case "syncBegin", "syncReset", "syncData", "syncEnd", "syncPull": try await handleSync(message, session: session)
        case "offer": try await receiveOffer(message, session: session)
        case "chunk":
            try authenticated(session)
            if session.stopRequested != nil { return }
            guard let id = session.transferID, id == message.transferID, let sink = session.sink,
                  let fileID = message.fileID, let offset = message.offset, let bytes = message.bytes else { throw LANError.message("没有已接受的接收任务。") }
            let count = try await sink.append(fileID: fileID, at: offset, data: bytes)
            guard session.failure == nil, session.stopRequested == nil else { return }
            updateConfirmed(id, count)
            try await channel.send(LANMessage(kind: "ack", replyTo: message.request, transferID: id, offset: count))
        case "finish":
            try authenticated(session)
            if session.stopRequested != nil { return }
            guard let id = session.transferID, id == message.transferID, let sink = session.sink else { throw LANError.message("接收任务不存在。") }
            jobs[id]?.state = .verifying
            let marker = try await sink.preparePublication()
            guard session.failure == nil, session.stopRequested == nil, var record = jobs[id] else { return }
            record.publication = marker
            jobs[id] = record
            saveRecord(record)
            guard store.flush() else { throw LANError.message("无法持久保存发布计划，已保留接收进度。") }
            let paths = try await sink.finish()
            jobs[id]?.receivedPaths = paths; jobs[id]?.stagingPath = nil
            finishJob(id, state: .completed, detail: "文件校验通过，已保存到独立接收目录。")
            session.sink = nil; session.transferID = nil
            guard store.flush() else { throw LANError.message("接收完成记录无法保存。") }
            try await channel.send(LANMessage(kind: "complete", replyTo: message.request, transferID: id))
        case "pause", "cancel":
            try authenticated(session)
            guard let id = message.transferID else { throw LANError.message("传输标识无效。") }
            if message.kind == "cancel", session.transferID != id {
                if message.resumeVersion == 1 {
                    try await channel.send(LANMessage(kind: "stopped", replyTo: message.request, transferID: id))
                }
                if let record = jobs[id], record.deviceID == session.peerID, record.canResume { discardTransfer(record) }
                return
            }
            guard id == session.transferID, message.kind == "cancel" || session.supportsResume else {
                throw LANError.message("请求不属于当前任务。")
            }
            if session.stopRequested != .cancelled {
                session.stopRequested = message.kind == "pause" ? .paused : .cancelled
            }
            session.worker?.cancel()
            if session.supportsResume, message.resumeVersion == 1 {
                try await channel.send(LANMessage(kind: "stopped", replyTo: message.request, transferID: id))
            }
            throw LANError.cancelled
        default: throw LANError.message("收到不支持的协议消息。")
        }
    }
    func confirmPair(_ request: LANPairRequest, accept: Bool) {
        guard let session = sessions[request.id], request.expires > Date(), (!accept || !session.localAccepted) else { return }
        Task {
            do {
                if !accept { try await session.channel.send(LANMessage(kind: "pairReject")); session.channel.close(LANError.rejected); return }
                session.localAccepted = true
                if let i = pairRequests.firstIndex(where: { $0.id == request.id }) { pairRequests[i].accepted = true }
                try await session.channel.send(LANMessage(kind: "pairAccept"))
                try await commitPair(session)
            } catch { session.channel.close(error) }
        }
    }
    private func commitPair(_ session: LANSession) async throws {
        guard session.localAccepted, session.remoteAccepted, !session.sentReady, let id = session.peerID else { return }
        let value = LANDevice(id: id, name: session.peerName, address: session.address)
        store.update { data in
            if data.devices == nil { data.devices = [] }
            if let i = data.devices?.firstIndex(where: { $0.id == id }) { data.devices?[i] = value } else { data.devices?.append(value) }
        }
        guard store.flush() else {
            store.update { data in if let i = data.devices?.firstIndex(where: { $0.id == id }) { data.devices?[i].trusted = false } }
            throw LANError.message("无法保存配对信息，连接已停止。")
        }
        pairRequests.removeAll { $0.id == session.channel.id }
        try await ready(session)
    }
    private func ready(_ session: LANSession) async throws {
        let cancelled = history.filter {
            $0.deviceID == session.peerID && $0.state == .cancelled && $0.supportsResume == true
        }.prefix(200).map(\.id)
        session.sentReady = true
        guard let peer = session.peerID else { throw LANError.message("缺少设备身份。") }
        let renewable = session.supportsResume && relayPeers.contains(peer) && allowsRelayContinuation(peer)
        let receipt = history.first { $0.deviceID == peer && !$0.outgoing && $0.state == .completed }
        try await session.channel.send(LANMessage(kind: "ready", cancelledTransfers: session.supportsResume ? cancelled : nil,
            relayRenewal: renewable, continuationID: renewable ? relayContinuations[peer] : nil,
            completedID: renewable ? receipt?.id : nil))
    }
    private func authenticated(_ session: LANSession) throws {
        guard session.ready, let id = session.peerID, devices.contains(where: { $0.id == id && $0.trusted }) else { throw LANError.message("设备尚未配对或信任已撤销。") }
    }
    func disconnect(_ deviceID: String, error: Error = LANError.cancelled) {
        for session in Array(sessions.values) where session.peerID == deviceID || session.expectedID == deviceID { session.channel.close(error) }
    }
    func unpair(_ deviceID: String) {
        store.update { data in if let i = data.devices?.firstIndex(where: { $0.id == deviceID }) { data.devices?[i].trusted = false } }
        for job in tasks where job.deviceID == deviceID && job.activeOrResumable { cancelTransfer(job.id) }
        disconnect(deviceID); discardSyncCheckpoint(deviceID); _ = store.flush()
        notice = "已解除配对，设备卡片需要重新配对；已接收文件保留。"
    }
    private func closed(_ session: LANSession, error: Error) {
        syncBuffers.removeValue(forKey: session.channel.id)
        sessions[session.channel.id] = nil
        if session.ready, let id = session.peerID { connected.remove(id) }
        pairRequests.removeAll { $0.id == session.channel.id }; receiveRequests.removeAll { $0.sessionID == session.channel.id }
        session.failure = error
        if session.worker != nil { session.worker?.cancel() }
        else if let id = session.transferID, let job = jobs[id], !job.state.terminal {
            Task {
                let keep = job.supportsResume == true && session.stopRequested != .cancelled
                let published = await session.sink?.cancel(keepPartial: keep)
                if let published {
                    jobs[id]?.receivedPaths = published
                    finishJob(id, state: .completed, detail: "接收文件已在断开前校验并保存。")
                } else {
                    if !keep, let partial = job.partial { try? FileManager.default.removeItem(at: partial) }
                    finishJob(id, state: session.stopRequested ?? .failed, detail: error.localizedDescription,
                              renew: shouldContinue(session, job: job, error: error))
                }
            }
        }
        if let peer = session.peerID ?? session.expectedID { syncConnectionClosed?(peer, error) }
        recordConnection(session, result: error.localizedDescription)
        notice = error.localizedDescription
    }
    private func recordConnection(_ session: LANSession, result: String) {
        let value = LANConnectionRecord(deviceID: session.peerID, name: session.peerName, address: session.address, result: result)
        store.update { data in data.connectionHistory = [value] + Array((data.connectionHistory ?? []).prefix(99)) }
    }
    private func tick() {
        let now = Date()
        for session in Array(sessions.values) {
            if !session.hello && now.timeIntervalSince(session.createdAt) > 12 { session.channel.close(LANError.transient("连接超时，请检查地址、端口与防火墙。")); continue }
            if let request = pairRequests.first(where: { $0.id == session.channel.id }), request.expires < now { session.channel.close(LANError.message("配对确认已过期。")); continue }
            session.channel.checkTimeout(now: now, idle: !session.ready ? 120 : session.transferID == nil ? 600 : 150)
        }
        if let expiry = pairingUntil, expiry < now { pairingUntil = nil }
    }
    func chooseFiles(for deviceID: String, appending: Bool = false) {
        guard connected.contains(deviceID) else { notice = "请先连接已配对设备。"; return }
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.begin { [weak self] response in
            guard let self, response == .OK else { return }
            stageFiles(panel.urls, for: deviceID, appending: appending)
        }
    }
    func stageFiles(_ urls: [URL], for deviceID: String, appending: Bool = false, staged: URL? = nil) {
        do {
            let references = try urls.map { url -> FileReference in
                if let staged, url.deletingLastPathComponent().path == staged.path {
                    return try FileReference(staged: url, bytes: VaultRecord(url).read().count)
                }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LANError.message("仅支持普通文件，文件夹请先压缩。") }
                return try FileReference(url: url)
            }
            let merged = (appending ? draftFiles : []) + references
            guard merged.count <= 100 else { throw LANError.message("每批最多 100 个文件。") }
            draftFiles = merged; composerDeviceID = deviceID; selection = deviceID; page = "已配对设备"; onAttention?()
        } catch { notice = error.localizedDescription }
    }
    func retry(_ record: LANTransferRecord) {
        guard record.outgoing else { notice = "接收失败请让发送端重新发送。"; return }
        if record.canResume {
            guard let current = jobs[record.id], current.canResume, current.outgoing,
                  let device = devices.first(where: { $0.id == current.deviceID && $0.trusted }) else {
                notice = "续传任务已失效或设备已解除配对。"; return
            }
            if !connected.contains(device.id) {
                guard !sessions.values.contains(where: { $0.resumeOnConnect == record.id }) else { return }
                connect(nearby.first { $0.id == device.id }?.address ?? device.address, expectedID: device.id, resumeID: record.id)
            } else {
                _ = sendFiles(current.sources, to: current.deviceID, resuming: current)
            }
            return
        }
        draftFiles = record.sources; composerDeviceID = record.deviceID; selection = record.deviceID; page = "已配对设备"; onAttention?()
        notice = "已恢复发送清单；将重新读取文件并再次请求对方确认。"
    }
    func sendDraft() {
        guard let id = composerDeviceID else { return }
        let files = draftFiles
        let handoffID = handoffFolder.flatMap { UUID(uuidString:$0.lastPathComponent) }
        if sendFiles(files, to: id, handoffID:handoffID) { composerDeviceID = nil; draftFiles = []; page = "传输任务" }
    }
    @discardableResult func sendFiles(_ files: [FileReference], to deviceID: String, resuming previous: LANTransferRecord? = nil, automatic: Bool = false, handoffID: UUID? = nil) -> Bool {
        guard !store.isReadOnly, let session = sessions.values.first(where: { $0.peerID == deviceID && $0.ready }),
              session.transferID == nil else { notice = "设备未连接或已有传输任务，请连接或等待后重试。"; return false }
        guard !files.isEmpty, files.count <= 100 else { notice = "请选择 1–100 个文件。"; return false }
        guard previous == nil || session.supportsResume else { notice = "对端版本不支持续传，请更新或取消后重新发送。"; return false }
        var record = previous ?? LANTransferRecord(deviceID: deviceID, deviceName: session.peerName, outgoing: true, sources: files)
        if automatic {
            guard session.renewsRelay, session.automaticID == record.id, isRenewing(record),
                  allowsRelayContinuation(deviceID) else { return false }
        } else {
            session.automaticID = nil
            relayContinuations[deviceID] = nil
        }
        if previous == nil { record.handoffID = handoffID }
        record.state = .preparing
        record.startedAt = nil
        record.finishedAt = nil
        record.detail = previous == nil ? "" : "正在核对源文件…"
        record.supportsResume = session.supportsResume
        session.stopRequested = nil
        let id = record.id; jobs[id] = record; session.transferID = id; saveRecord(record)
        session.worker = Task { [weak self] in
            guard let self else { return }
            var batch: LANPreparedBatch?
            defer { batch?.cleanup(); session.transferID = nil; session.worker = nil }
            do {
                let staged = record.handoffID.map { dataDirectory.appendingPathComponent("handoff-outbox").appendingPathComponent($0.uuidString) }
                let urls = try files.map { file in
                    let url = URL(fileURLWithPath: file.location)
                    if let staged, url.deletingLastPathComponent().path == staged.path { return url }
                    return try file.resolvedURL()
                }
                let cache = dataDirectory.appendingPathComponent("transfer-cache")
                let preparation = Task.detached { try LANPreparedBatch.prepare(urls, under: cache, staged: staged) }
                batch = try await withTaskCancellationHandler { try await preparation.value } onCancel: { preparation.cancel() }
                try Task.checkCancellation(); try authenticated(session)
                guard let prepared = batch else { throw LANError.message("发送快照不存在。") }
                let manifest = try previous.map { try prepared.matching($0.files) } ?? prepared.files
                let total = try LANFileRules.validate(manifest)
                jobs[id]?.files = manifest; jobs[id]?.totalBytes = total; jobs[id]?.state = .waiting
                jobs[id]?.detail = "等待对方确认接收。"
                saveRecord(jobs[id]!)
                guard store.flush() else { throw LANError.message("发送任务保存失败。") }
                if automatic {
                    guard session.automaticID == id, isRenewing(record), allowsRelayContinuation(deviceID) else {
                        throw LANError.message("自动续传已停止。")
                    }
                }
                let response = try await session.channel.request(LANMessage(kind: "offer", transferID: id, files: manifest, relayRenewal: automatic), timeout: 120)
                try Task.checkCancellation()
                guard response.transferID == id else { throw LANError.message("接收响应无效。") }
                if response.kind == "hold" { throw LANError.message("对方暂停了自动续传。") }
                if response.kind == "reject" { throw LANError.rejected }
                if response.kind == "complete", previous != nil, response.offset == total {
                    jobs[id]?.resumedAt = total
                    finishJob(id, state: .completed, detail: "接收端已保存，无需重传。")
                    return
                }
                guard response.kind == "accept", !session.supportsResume || response.offset != nil else { throw LANError.message("接收响应无效。") }
                var sent = session.supportsResume ? response.offset ?? 0 : 0
                guard sent >= 0, sent <= total, previous != nil || sent == 0 else { throw LANError.message("对端续传位置无效。") }
                if automatic && sent < record.completedBytes {
                    throw LANError.message("接收端进度回退，请手动检查后重试。")
                }
                relayContinuations[deviceID] = nil
                session.automaticID = nil
                jobs[id]?.resumedAt = sent; jobs[id]?.completedBytes = sent
                jobs[id]?.detail = ""; jobs[id]?.state = .transferring; jobs[id]?.startedAt = Date()
                var skipped = sent
                for (index, file) in manifest.enumerated() {
                    if skipped >= file.size { skipped -= file.size; continue }
                    var offset = skipped
                    skipped = 0
                    if offset > 0 {
                        let length = offset
                        let check = Task.detached { try prepared.verifyPrefix(index: index, length: length, proof: response.detail) }
                        try await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
                    }
                    while offset < file.size {
                        let bytes = try prepared.chunk(index: index, offset: offset)
                        try Task.checkCancellation(); try authenticated(session)
                        let ack = try await session.channel.request(LANMessage(kind: "chunk", transferID: id, fileID: file.id, offset: offset, bytes: bytes))
                        sent += Int64(bytes.count); offset += Int64(bytes.count)
                        guard ack.kind == "ack", ack.transferID == id, ack.offset == sent else { throw LANError.message("文件块确认无效。") }
                        try Task.checkCancellation()
                        updateConfirmed(id, sent)
                        if sent < total, session.renewsRelay, allowsRelayContinuation(deviceID),
                           relayRenewalDue?(deviceID) == true {
                            session.channel.close(LANError.transient("中转会话即将到期，正在续接。"))
                            throw CancellationError()
                        }
                    }
                }
                try Task.checkCancellation()
                jobs[id]?.state = .verifying
                let completed = try await session.channel.request(LANMessage(kind: "finish", transferID: id), timeout: 60)
                guard completed.kind == "complete", completed.transferID == id else { throw LANError.message("未收到接收端完成确认。") }
                finishJob(id, state: .completed, detail: "接收端已完成校验并确认保存。")
            } catch {
                if jobs[id]?.state.terminal != true {
                    let failure = session.failure ?? error
                    let state: LANTransferState
                    if let stop = session.stopRequested { state = stop }
                    else if case .rejected = failure as? LANError { state = .rejected }
                    else { state = .failed }
                    batch?.cleanup(); batch = nil
                    let renew = jobs[id].map { shouldContinue(session, job: $0, error: failure) } ?? false
                    finishJob(id, state: state, detail: failure.localizedDescription, renew: renew)
                    if state != .rejected && session.stopRequested == nil { session.channel.close(error) }
                }
            }
        }
        return true
    }
    private func receiveOffer(_ message: LANMessage, session: LANSession) async throws {
        try authenticated(session)
        guard session.transferID == nil, let id = message.transferID, UUID(uuidString: id) != nil,
              let files = message.files, let peerID = session.peerID else { throw LANError.message("无效的传输请求。") }
        let total = try LANFileRules.validate(files)
        let automatic = message.relayRenewal == true
        if automatic {
            let saved = jobs[id] ?? history.first { $0.id == id }
            guard session.renewsRelay, allowsRelayContinuation(peerID), let saved,
                  saved.state == .completed || (session.automaticID == id && isRenewing(saved)
                      && saved.state == .failed && saved.partial != nil) else {
                try await session.channel.send(LANMessage(kind: "hold", replyTo: message.request, transferID: id))
                return
            }
        }
        var record = LANTransferRecord(id: id, deviceID: peerID, deviceName: session.peerName, outgoing: false,
                                       state: .waiting, files: files, totalBytes: total, supportsResume: session.supportsResume)
        if let prior = jobs[id] ?? history.first(where: { $0.id == id }) {
            guard session.supportsResume, prior.supportsResume == true, prior.deviceID == peerID, !prior.outgoing,
                  prior.files == files, prior.totalBytes == total else { throw LANError.message("续传身份或文件清单不匹配。") }
            if prior.state == .completed {
                guard store.flush() else { throw LANError.message("接收完成记录无法保存。") }
                try await session.channel.send(LANMessage(kind: "complete", replyTo: message.request, transferID: id, offset: total))
                return
            }
            guard prior.canResume else {
                try await session.channel.send(LANMessage(kind: "reject", replyTo: message.request, transferID: id))
                return
            }
            record = prior
            record.state = .waiting
            record.finishedAt = nil
            record.startedAt = nil
            record.detail = "请确认是否从原接收目录续传。"
        }
        if !automatic {
            session.automaticID = nil
            relayContinuations[peerID] = nil
        }
        session.stopRequested = nil
        session.transferID = id; jobs[id] = record; saveRecord(record)
        let request = LANReceiveRequest(id: id, sessionID: session.channel.id, message: message)
        if automatic, let original = record.partial {
            await acceptTransfer(request, session: session, destination: original.deletingLastPathComponent())
            return
        }
        receiveRequests.append(request)
        page = "传输任务"; notice = "\(session.peerName) 请求发送 \(files.count) 个文件，请检查文件列表与接收目录。"; onAttention?()
    }
    func respondToReceive(_ request: LANReceiveRequest, destination: URL?) async {
        guard let session = sessions[request.sessionID], session.transferID == request.id,
              receiveRequests.contains(where: { $0.sessionID == request.sessionID && $0.id == request.id }) else { return }
        receiveRequests.removeAll { $0.id == request.id }
        await acceptTransfer(request, session: session, destination: destination)
    }

    private func acceptTransfer(_ request: LANReceiveRequest, session: LANSession, destination: URL?) async {
        do {
            if let destination {
                try authenticated(session)
                let partial = jobs[request.id]?.partial
                let parent = partial?.deletingLastPathComponent() ?? destination
                guard partial == nil || parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path else {
                    throw LANError.message("原接收目录已改变。")
                }
                let sink = try LANIncomingBatch(files: request.message.files ?? [], parent: parent, transferID: request.id, resuming: partial != nil)
                session.sink = sink
                jobs[request.id]?.stagingPath = sink.staging.path
                jobs[request.id]?.detail = "正在检查接收进度…"
                saveRecord(jobs[request.id]!)
                guard store.flush() else { throw LANError.message("无法保存接收任务，传输已停止。") }
                let (start, proof): (Int64, String?) = partial == nil ? (0, nil) : try await sink.restore()
                guard session.failure == nil, session.stopRequested == nil else { return }
                if request.message.relayRenewal == true {
                    guard let job = jobs[request.id], isRenewing(job), allowsRelayContinuation(job.deviceID),
                          start >= job.completedBytes else { throw LANError.message("接收进度或续传许可已变更，请手动检查。") }
                    relayContinuations[job.deviceID] = nil
                    session.automaticID = nil
                }
                jobs[request.id]?.completedBytes = start; jobs[request.id]?.resumedAt = start
                jobs[request.id]?.state = .transferring; jobs[request.id]?.startedAt = Date(); jobs[request.id]?.detail = ""
                try await session.channel.send(LANMessage(kind: "accept", replyTo: request.message.request, transferID: request.id,
                                                           offset: start, detail: proof))
            } else {
                if let partial = jobs[request.id]?.partial { try? FileManager.default.removeItem(at: partial) }
                finishJob(request.id, state: .rejected, detail: "已拒绝接收。")
                session.transferID = nil
                try await session.channel.send(LANMessage(kind: "reject", replyTo: request.message.request, transferID: request.id))
            }
        } catch { session.channel.close(error) }
    }
    func pauseTransfer(_ id: String) { stopTransfer(id, pause: true) }
    func cancelTransfer(_ id: String) { stopTransfer(id, pause: false) }
    private func stopTransfer(_ id: String, pause: Bool) {
        guard let job = jobs[id] else { return }
        if job.canResume, pause, isRenewing(job) {
            relayContinuations[job.deviceID] = nil
            var paused = job
            paused.state = .paused
            paused.detail = "已暂停中转续传，保留接收进度。"
            jobs[id] = paused
            saveRecord(paused)
            _ = store.flush()
            return
        }
        if job.canResume, !pause {
            discardTransfer(job)
            if let session = sessions.values.first(where: { $0.ready && $0.peerID == job.deviceID && $0.supportsResume }) {
                Task { try? await session.channel.send(LANMessage(kind: "cancel", transferID: id)) }
            }
            return
        }
        guard !job.state.terminal, let session = sessions.values.first(where: { $0.transferID == id }),
              session.stopRequested == nil, !pause || (session.supportsResume && (job.state == .transferring || isRenewing(job))) else { return }
        session.stopRequested = pause ? .paused : .cancelled
        jobs[id]?.detail = pause ? "正在暂停…" : "正在取消并清理临时文件…"
        session.worker?.cancel()
        Task {
            // Wait for the peer to register the stop before tearing down a socket with data in flight.
            let stop = LANMessage(kind: pause ? "pause" : "cancel", transferID: id, resumeVersion: session.supportsResume ? 1 : nil)
            if session.supportsResume {
                _ = try? await session.channel.request(stop, timeout: 5)
            } else {
                try? await session.channel.send(stop)
            }
            session.channel.close(LANError.cancelled)
        }
    }
    private func discardTransfer(_ record: LANTransferRecord) {
        if let url = record.partial { try? FileManager.default.removeItem(at: url) }
        finishJob(record.id, state: .cancelled, detail: "已取消续传。")
    }
    private func updateConfirmed(_ id: String, _ count: Int64) {
        guard var job = jobs[id], !job.state.terminal else { return }
        let interval: Int64 = 4 * 1024 * 1024
        let checkpoint = job.completedBytes / interval != count / interval
        job.completedBytes = count
        jobs[id] = job
        if checkpoint { saveRecord(job) }
    }
    private func finishJob(_ id: String, state: LANTransferState, detail: String, renew: Bool = false) {
        guard var job = jobs[id], !job.state.terminal || (job.canResume && state == .cancelled) else { return }
        if isRenewing(job) { relayContinuations[job.deviceID] = nil }
        job.state = state; job.finishedAt = Date(); job.detail = detail
        if renew && state == .failed && job.canResume { relayContinuations[job.deviceID] = id }
        if job.canResume {
            job.detail = state == .paused ? "已暂停，保留接收进度。" : detail
            job.detail += job.outgoing ? " 可重试续传。" : " 等待发送方发起续传。"
        } else { job.stagingPath = nil; job.publication = nil }
        if state == .completed { job.completedBytes = job.totalBytes }
        if state == .cancelled { job.detail = "已取消传输。" }
        jobs[id] = job
        saveRecord(job)
        _ = store.flush()
        if job.outgoing && !job.activeOrResumable, let folderID = job.handoffID {
            let folder = dataDirectory.appendingPathComponent("handoff-outbox").appendingPathComponent(folderID.uuidString)
            HandoffDraft.discard(folder)
        }
        notice = job.detail
        let expired = tasks.filter { !$0.activeOrResumable }.dropFirst(30).map(\.id)
        expired.forEach { jobs[$0] = nil }
    }
    private func saveRecord(_ record: LANTransferRecord) {
        store.update { data in
            var records = data.transferHistory ?? []; records.removeAll { $0.id == record.id }; records.insert(record, at: 0)
            // Never trim active records, since they also identify crash-cleanup staging directories.
            let active = records.filter { $0.activeOrResumable }, finished = records.filter { !$0.activeOrResumable }
            data.transferHistory = active + Array(finished.prefix(200))
        }
    }
    func rename(_ deviceID: String, to name: String) {
        store.update { data in if let i = data.devices?.firstIndex(where: { $0.id == deviceID }) { data.devices?[i].name = String(name.prefix(80)) } }
    }
    func status(_ device: LANDevice) -> String {
        if !device.trusted { return "需重新配对" }
        if connected.contains(device.id) { return "已连接 · 身份已验证" }
        return nearby.contains(where: { $0.id == device.id }) ? "附近可发现 · 未连接" : "未连接 · 可尝试上次地址"
    }
    nonisolated static func interfaceAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var cursor = first, values: [String] = []
        while let pointer = cursor {
            let entry = pointer.pointee; cursor = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: entry.ifa_name)
            guard !name.hasPrefix("utun"), !name.hasPrefix("awdl"), !name.hasPrefix("llw") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                values.append(name + ": " + String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
        }
        return values.sorted()
    }

}
