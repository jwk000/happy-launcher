import AppKit
import Combine
import Network

@MainActor
final class SyncController: ObservableObject {
    let store: WorkspaceStore
    let devices: DeviceController
    @Published var selection: String?
    @Published var page = "范围"
    @Published var notice = "请选择配对设备，明确选择发送对象与接收类型，再启用同步。"
    @Published var busy: Set<String> = []
    @Published var progress: [String: Double] = [:]
    @Published var relayStatus = "中转未连接"
    private var jobs: [String: Task<Void, Never>] = [:]
    @Published private(set) var recovery: [String: SyncRecovery] = [:]
    private var observers: Set<AnyCancellable> = []
    private var relays: [String: RelayBridge] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var connecting: [String: Task<Void, Never>] = [:]
    private var credentials: [String: String] = [:]
    private var generations: [String: UUID] = [:]
    private var jobIDs: [String: UUID] = [:]
    private var stopped = false
    private var reconcileQueued = false
    enum Availability: Equatable {
        case ready, sleeping, offline, waking, switching
        var detail: String {
            switch self {
            case .ready: return ""
            case .sleeping: return "系统休眠 · 等待唤醒"
            case .offline: return "网络离线 · 等待网络恢复"
            case .waking: return "系统已唤醒 · 等待网络稳定"
            case .switching: return "网络已切换 · 等待网络稳定"
            }
        }
    }
    @Published private(set) var availability = Availability.ready
    private var pathMonitor: NWPathMonitor?
    private var previousPath: NWPath?
    private var online = true
    private var settling: Task<Void, Never>?
    private var manualAttempts: Set<String> = []
    private var directAttempts: Set<String> = []
    // Injectable timing and credential lookup keep recovery tests on the production path.
    var retryDelay: (Int) -> TimeInterval = { min(60, SyncRecovery.delay($0) * Double.random(in: 0.8...1.2)) }
    var relayRenewalInterval: Duration = RelayBridge.defaultRenewalInterval
    var credentialLookup: (String) throws -> String = { try RelayCredential.readOrSave("", account: $0) }
    var onAttention: (() -> Void)?
    var profiles: [SyncProfile] { store.data.syncState?.profiles ?? [] }
    var state: SyncState { store.data.syncState ?? SyncState() }
    func conflictCount(_ peer: String) -> Int { let keys = profiles.first { $0.id == peer }?.keys ?? []; return conflicts.keys.filter { keys.contains($0) }.count }
    var selected: SyncProfile? { profiles.first { $0.id == selection } }
    var conflicts: [String: [SyncRevision]] {
        let revisions = state.revisions
        return Dictionary(uniqueKeysWithValues: Set(revisions.values.map(\.key)).compactMap { key in
            let heads = SyncCodec.heads(revisions, key: key)
            return heads.count > 1 ? (key, heads) : nil
        })
    }
    init(store: WorkspaceStore, devices: DeviceController) {
        self.store = store; self.devices = devices
        store.update { if $0.syncState == nil { $0.syncState = SyncState() } }
        _ = store.flush()
        devices.receiveSync = { [weak self] data, peer in guard let self else { throw LANError.cancelled }; return try receive(data, from: peer) }
        devices.makeSync = { [weak self] peer in guard let self else { throw LANError.cancelled }; return try makeBatch(for: peer) }
        devices.allowSync = { [weak self] peer in self?.profiles.contains { $0.id == peer && !$0.paused } ?? false }
        devices.relayRenewalDue = { [weak self] peer in self?.relays[peer]?.renewalDue == true }
        devices.syncConnectionClosed = { [weak self] peer, error in
            guard let self else { return }
            let direct = directAttempts.remove(peer) != nil
            guard !busy.contains(peer), relays[peer] != nil || direct else { return }
            if case .cancelled = error as? LANError { return }
            // Manual cancellation invalidates the bridge before closing its inner channel.
            failed(peer, error: error)
        }
        devices.$connected.sink { [weak self] _ in self?.queueReconcile() }.store(in: &observers)
        devices.$enabled.sink { [weak self] _ in self?.queueReconcile() }.store(in: &observers)
        devices.$listenPort.sink { [weak self] _ in self?.queueReconcile() }.store(in: &observers)
        store.$data.sink { [weak self] _ in self?.queueReconcile() }.store(in: &observers)
    }

    func monitorSystemEvents(center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        guard pathMonitor == nil, !stopped else { return }
        center.publisher(for: NSWorkspace.willSleepNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.systemWillSleep() }.store(in: &observers)
        center.publisher(for: NSWorkspace.didWakeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.systemDidWake() }.store(in: &observers)
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                let available = path.status == .satisfied
                guard self.previousPath != path || self.online != available else { return }
                let initial = self.previousPath == nil
                self.previousPath = path
                if !initial || self.online != available {
                    self.networkChanged(available: available)
                }
            }
        }
        monitor.start(queue: .main)
    }

    func systemWillSleep() {
        guard !stopped, availability != .sleeping else { return }
        suspendRecovery(.sleeping)
        _ = store.flush()
    }

    func systemDidWake() {
        guard !stopped else { return }
        if let pathMonitor { online = pathMonitor.currentPath.status == .satisfied }
        suspendRecovery(online ? .waking : .offline)
    }

    func networkChanged(available: Bool) {
        guard !stopped else { return }
        online = available
        guard availability != .sleeping else { return }
        suspendRecovery(available ? .switching : .offline)
    }

    private func suspendRecovery(_ reason: Availability) {
        settling?.cancel()
        availability = reason
        for profile in profiles where !profile.paused && (profile.relayEnabled == true || profile.waiting) {
            let peer = profile.id
            guard recovery[peer]?.phase != .blocked else { continue }
            // A LAN file transfer shares the authenticated session. Do not tear it down on a path hint.
            guard !devices.tasks.contains(where: { $0.deviceID == peer && !$0.state.terminal }) else { continue }
            stopRuntime(peer, interruption: LANError.transient(reason.detail))
            recovery[peer] = profile.automaticRecovery == false
                ? SyncRecovery(phase: .blocked, detail: "自动恢复已关闭，可手动重试") : nil
        }
        guard reason == .waking || reason == .switching else { return }
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, !Task.isCancelled, !stopped, online else { return }
            devices.refreshAfterNetworkChange()
            availability = .ready
            // Re-read the profiles now. A pause or cancel during the debounce takes priority.
            reconcile()
        }
    }

    func addProfile(_ id: String) {
        guard devices.devices.contains(where: { $0.id == id && $0.trusted }) else { return }
        if !profiles.contains(where: { $0.id == id }) { store.update { $0.syncState?.profiles.append(SyncProfile(id: id)) } }
        selection = id
    }
    func editProfile(_ id: String, _ change: (inout SyncProfile) -> Void) {
        let previous = profiles.first { $0.id == id }
        store.update { data in if let i = data.syncState?.profiles.firstIndex(where: { $0.id == id }) { change(&data.syncState!.profiles[i]) } }
        if let previous, let current = profiles.first(where: { $0.id == id }),
           previous.relayURL != current.relayURL || previous.relayFingerprint != current.relayFingerprint {
            stopRuntime(id); credentials[id] = nil
            recovery[id] = SyncRecovery(phase: .blocked, detail: "中转设置已修改，请重新开启连接。")
        }
    }
    func pause(_ id: String, _ paused: Bool) {
        editProfile(id) { $0.paused = paused }
        if paused { stopRuntime(id); recovery[id] = SyncRecovery(phase: .stopped, detail: "同步已暂停，待完成任务保留") }
        else { recovery[id] = nil; queueReconcile() }
        _ = store.flush()
    }
    func removeProfile(_ id: String) {
        cancel(id); store.update { $0.syncState?.profiles.removeAll { $0.id == id } }
        notice = "已移出同步集合；配对、现有配置和修订仍保留。重新加入时全量对账。"
    }
    func includeDependencies(_ id: String) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let objects = SyncCodec.objects(store.data)
        let dependencies = profile.keys.reduce(into: Set<String>()) { $0.formUnion(SyncCodec.dependencies(key: $1, payload: objects[$1])) }
        editProfile(id) { $0.keys.formUnion(dependencies) }
    }
    func missingDependencies(_ profile: SyncProfile) -> Set<String> {
        let objects = SyncCodec.objects(store.data)
        return profile.keys.reduce(into: Set<String>()) { $0.formUnion(SyncCodec.dependencies(key: $1, payload: objects[$1])) }.subtracting(profile.keys)
    }
    func makeBatch(for peer: String) throws -> Data {
        guard let profile = profiles.first(where: { $0.id == peer }), !profile.paused,
              devices.devices.contains(where: { $0.id == peer && $0.trusted }) else { throw WorkspaceError.message("此设备尚未启用配置同步，或信任已撤销。") }
        guard missingDependencies(profile).isEmpty else { throw WorkspaceError.message("工作空间包含未勾选的依赖，请补齐范围后同步。") }
        guard store.flush() else { throw WorkspaceError.message("本机配置保存失败，未发送。") }
        var batch = SyncBatch(revisions: state.revisions.values.filter { profile.keys.contains($0.key) }.sorted { $0.id < $1.id })
        // Content-addressed UUID: losing an ACK and retrying the same snapshot cannot enqueue it twice.
        let digest = SyncCodec.hash(Data(([state.author, peer] + batch.revisions.map(\.id)).joined(separator: ":").utf8))
        let hex = Array(digest.prefix(32))
        batch.id = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hex[$0]) }.joined(separator: "-")
        try SyncCodec.validate(batch)
        return try SyncCodec.encode(batch)
    }
    @discardableResult func receive(_ data: Data, from peer: String) throws -> String {
        guard data.count <= SyncCodec.maximumBatch, let profile = profiles.first(where: { $0.id == peer }), !profile.paused,
              devices.devices.contains(where: { $0.id == peer && $0.trusted }) else { throw WorkspaceError.message("接收端未启用此设备的配置同步。") }
        let batch = try JSONDecoder().decode(SyncBatch.self, from: data); try SyncCodec.validate(batch)
        guard batch.revisions.allSatisfy({ profile.receiveKinds.contains($0.kind?.rawValue ?? String($0.key.split(separator: ":").first ?? "")) }) else { throw WorkspaceError.message("批次包含接收范围外的对象，请先在接收端调整范围。") }
        if state.receivedBatchIDs.contains(batch.id) { return "该批次已持久接收；不会重复应用。" }
        // Compare explicitly across pending batches; all snapshots include ancestry and may overlap.
        let known = Set(state.revisions.keys).union(state.pending.flatMap { $0.batch.revisions.map(\.id) })
        let hasChanges = batch.revisions.contains { !known.contains($0.id) }
        var value = store.data
        guard !hasChanges || state.pending.count < 20 else { throw WorkspaceError.message("待审核批次已达 20 个，请先处理后重试。") }
        if hasChanges { value.syncState?.pending.append(SyncPending(peer: peer, batch: batch)) }
        let kinds = Set(batch.revisions.compactMap { $0.kind?.rawValue ?? $0.key.split(separator: ":").first.map(String.init) })
        if value.syncState?.receipts == nil { value.syncState?.receipts = [:] }
        value.syncState?.receipts?[peer] = SyncReceipt(batch: batch.id, size: data.count, digest: SyncCodec.hash(data), kinds: kinds)
        value.syncState?.receivedBatchIDs.append(batch.id)
        if (value.syncState?.receivedBatchIDs.count ?? 0) > 500 { value.syncState?.receivedBatchIDs.removeFirst() }
        appendHistory(&value, peer: peer, result: hasChanges ? "已接收待审核" : "无需变更", detail: "已校验并保存本机；\(Set(batch.revisions.map(\.key)).count) 个对象。")
        try store.commit(value)
        notice = hasChanges ? "收到配置，已保存到本机待审核；当前编辑内容尚未改动。" : "对端配置已对账，无新修订。"
        if hasChanges { onAttention?() }
        return hasChanges ? "对端已持久接收，等待对端审核应用。" : "对端已对账，无新修订。"
    }
    func review(_ pending: SyncPending) throws {
        guard state.pending.contains(where: { $0.id == pending.id }), let profile = profiles.first(where: { $0.id == pending.peer }), !profile.paused,
              devices.devices.contains(where: { $0.id == pending.peer && $0.trusted }),
              pending.batch.revisions.allSatisfy({ profile.receiveKinds.contains($0.kind?.rawValue ?? "") }) else { throw WorkspaceError.message("设备已撤销、同步暂停或范围已变化；待审核内容保留。") }
        var value = store.data
        for revision in pending.batch.revisions {
            if let existing = value.syncState?.revisions[revision.id], existing != revision { throw WorkspaceError.message("修订内容冲突，停止应用。") }
            value.syncState?.revisions[revision.id] = revision
        }
        var applied = 0, unresolved = 0
        let keys = Set(pending.batch.revisions.map(\.key))
        // Dependencies are applied before layouts; conflicts keep the current local version.
        for key in keys.sorted(by: { ($0.hasPrefix("layout:") ? 1 : 0, $0) < ($1.hasPrefix("layout:") ? 1 : 0, $1) }) {
            let heads = SyncCodec.heads(value.syncState!.revisions, key: key)
            guard heads.count == 1, let revision = heads.first else { unresolved += 1; continue }
            guard value.syncState?.applied[key] != revision.id else { continue }
            if revision.kind == nil || revision.schema != 1 { unresolved += 1; continue }
            let available = Set(SyncCodec.objects(value).keys)
            if !SyncCodec.dependencies(key: key, payload: revision.payload).isSubset(of: available) { unresolved += 1; continue }
            try SyncCodec.apply(revision, to: &value); value.syncState?.applied[key] = revision.id; applied += 1
        }
        if let i = value.syncState?.profiles.firstIndex(where: { $0.id == pending.peer }) { value.syncState?.profiles[i].keys.formUnion(keys) }
        value.syncState?.pending.removeAll { $0.id == pending.id }
        appendHistory(&value, peer: pending.peer, result: unresolved == 0 ? "已应用" : "存在冲突或待升级对象", detail: "应用 \(applied) 个对象；\(unresolved) 个对象保留待处理。")
        try store.commit(value)
        notice = "已应用 \(applied) 个对象，保留 \(unresolved) 个待处理对象。"; page = unresolved > 0 ? "冲突" : "变更记录"
    }
    func applyDeferred(_ revision: SyncRevision) throws {
        let heads = SyncCodec.heads(state.revisions, key: revision.key)
        guard heads.count == 1, heads.first?.id == revision.id else { throw WorkspaceError.message("对象版本已变化，请刷新。") }
        var value = store.data
        guard SyncCodec.dependencies(key: revision.key, payload: revision.payload).isSubset(of: Set(SyncCodec.objects(value).keys)) else { throw WorkspaceError.message("布局依赖仍未就绪，请先处理相关对象冲突或重新接收依赖。") }
        try SyncCodec.apply(revision, to: &value); value.syncState?.applied[revision.key] = revision.id
        appendHistory(&value, peer: "本机", result: "已应用等待对象", detail: revision.key)
        try store.commit(value)
    }
    func reject(_ pending: SyncPending) {
        store.update { data in
            data.syncState?.pending.removeAll { $0.id == pending.id }
            if data.syncState?.receipts?[pending.peer]?.batch == pending.id {
                data.syncState?.receipts?[pending.peer] = nil
            }
            data.syncState?.receivedBatchIDs.removeAll { $0 == pending.id }
            appendHistory(&data, peer: pending.peer, result: "已忽略批次", detail: "未应用配置；对端下次对账可重新发送。")
        }
    }
    func resolve(key: String, choosing revisionID: String, mergedText: String? = nil, expectedHeads: Set<String>) throws {
        let heads = SyncCodec.heads(state.revisions, key: key)
        guard Set(heads.map(\.id)) == expectedHeads, let chosen = heads.first(where: { $0.id == revisionID }) else { throw WorkspaceError.message("对象已产生新修改，请刷新后重新处理冲突。") }
        var payload = chosen.payload
        if let mergedText, chosen.kind == .note, let bytes = payload { var note = try JSONDecoder().decode(NoteDocument.self, from: bytes); note.text = mergedText; payload = try SyncCodec.encode(note) }
        let revision = SyncRevision.make(key: key, parents: heads.map(\.id), author: state.author, payload: payload)
        var value = store.data; try SyncCodec.apply(revision, to: &value)
        value.syncState?.revisions[revision.id] = revision; value.syncState?.applied[key] = revision.id
        appendHistory(&value, peer: "本机", result: "冲突已处理", detail: key + "；原始修订仍保留。")
        try store.commit(value); notice = "冲突已处理；再次对账将合并结果发送给对端。"
    }
    func cancel(_ peer: String) {
        if busy.contains(peer) { history(peer, "已取消", "手动取消；已接收的内容仍保留待审核。") }
        editProfile(peer) { $0.waiting = false; $0.relayEnabled = false }
        stopRuntime(peer); devices.discardSyncCheckpoint(peer); credentials[peer] = nil
        recovery[peer] = SyncRecovery(phase: .stopped, detail: "已取消，不再自动重连或重试")
        _ = store.flush()
    }
    func synchronize(_ peer: String) {
        guard !busy.contains(peer), let profile = profiles.first(where: { $0.id == peer }), !profile.paused else { return }
        editProfile(peer) { $0.waiting = true }
        // An explicit retry may clear a business error, but never re-enables a cancelled relay.
        if recovery[peer]?.phase == .blocked || recovery[peer]?.phase == .stopped { recovery[peer] = nil }
        timers.removeValue(forKey: peer)?.cancel()
        if availability == .ready, devices.enabled, devices.connected.contains(peer) {
            exchange(peer)
        } else {
            if availability == .ready, devices.enabled { manualAttempts.insert(peer) }
            queueReconcile()
        }
        notice = "对账任务已保留；成功后自动移出队列，接收内容仍需审核。"
        _ = store.flush()
    }
    private func exchange(_ peer: String) {
        guard !busy.contains(peer), devices.connected.contains(peer), profiles.contains(where: { $0.id == peer && !$0.paused && $0.waiting }) else { return }
        let run = UUID(); jobIDs[peer] = run; busy.insert(peer); progress[peer] = 0
        jobs[peer] = Task { [weak self] in
            guard let self, !Task.isCancelled, jobIDs[peer] == run else { return }
            defer { if jobIDs[peer] == run { busy.remove(peer); jobs[peer] = nil; jobIDs[peer] = nil } }
            do {
                let data = try makeBatch(for: peer)
                let detail = try await devices.sendConfiguration(data, to: peer) { [weak self] value in
                    guard let self, jobIDs[peer] == run else { return }; progress[peer] = value
                }
                try Task.checkCancellation()
                try await devices.requestConfiguration(from: peer)
                try Task.checkCancellation()
                guard jobIDs[peer] == run else { return }
                editProfile(peer) { $0.lastExchange = Date(); $0.waiting = false }
                recovery[peer] = SyncRecovery(phase: .connected, detail: "已连接 · 对账完成", connectedAt: Date())
                history(peer, "已交换待审核", detail + " 已请求对端所选配置。")
                notice = detail + " 接收的变更需在待审核列表应用。"
                _ = store.flush()
            } catch {
                guard jobIDs[peer] == run, !Task.isCancelled else { return }
                notice = error.localizedDescription
                failed(peer, error: error)
            }
        }
    }
    func history(_ peer: String, _ result: String, _ detail: String) { store.update { appendHistory(&$0, peer: peer, result: result, detail: detail) } }
    private func appendHistory(_ data: inout WorkspaceData, peer: String, result: String, detail: String) {
        data.syncState?.history.insert(SyncHistory(peer: peer, result: result, detail: detail), at: 0)
        if (data.syncState?.history.count ?? 0) > 200 { let recent = Array(data.syncState!.history.prefix(200)); data.syncState?.history = recent }
    }
    func connectRelay(token: String) {
        guard let profile = selected, !profile.paused else { notice = "请选择并启用同步设备。"; return }
        editProfile(profile.id) { $0.relayEnabled = true }
        _ = store.flush()
        do {
            let secret = try RelayCredential.readOrSave(token, account: credentialAccount(profile))
            enableRelay(profile.id, credential: secret)
        } catch { recovery[profile.id] = SyncRecovery(phase: .blocked, detail: error.localizedDescription); relayStatus = error.localizedDescription }
    }
    func enableRelay(_ peer: String, credential: String) {
        guard let profile = profiles.first(where: { $0.id == peer }), !profile.paused else { return }
        stopRuntime(peer); credentials[peer] = credential; recovery[peer] = nil
        if availability == .ready, devices.enabled { manualAttempts.insert(peer) }
        editProfile(peer) { $0.relayEnabled = true }
        _ = store.flush(); queueReconcile()
    }
    func setAutomaticRecovery(_ peer: String, enabled: Bool) {
        editProfile(peer) { $0.automaticRecovery = enabled }
        if !enabled {
            devices.stopRelayContinuation(peer)
            timers.removeValue(forKey: peer)?.cancel()
            manualAttempts.remove(peer)
            if recovery[peer]?.phase == .retrying { recovery[peer] = SyncRecovery(phase: .blocked, detail: "自动恢复已关闭，可立即重试") }
        } else if !devices.connected.contains(peer), recovery[peer]?.phase == .blocked { retryNow(peer) }
        _ = store.flush()
    }
    func retryNow(_ peer: String) {
        guard !stopped, availability == .ready, devices.enabled,
              profiles.contains(where: { $0.id == peer && !$0.paused && ($0.relayEnabled == true || $0.waiting) }) else { return }
        stopRuntime(peer, interruption: LANError.transient("正在手动重连中转。"))
        recovery[peer] = nil; manualAttempts.insert(peer); queueReconcile()
    }

    func canRetryNow(_ peer: String) -> Bool {
        guard devices.enabled, availability == .ready, canCancel(peer),
              let profile = profiles.first(where: { $0.id == peer }), !profile.paused else { return false }
        return recovery[peer]?.phase == .retrying || recovery[peer]?.phase == .blocked
    }
    func status(_ peer: String) -> String {
        guard let profile = profiles.first(where: { $0.id == peer }) else { return "方案已移除" }
        if profile.paused { return "同步已暂停" }
        if !devices.devices.contains(where: { $0.id == peer && $0.trusted }) { return "设备信任已撤销" }
        if let state = recovery[peer], state.phase == .stopped { return state.detail }
        if !devices.enabled { return "网络服务未开启" }
        if let state = recovery[peer], state.phase == .blocked { return state.detail }
        if availability != .ready, profile.relayEnabled == true || profile.waiting {
            return availability.detail + (profile.waiting ? " · 对账已排队" : "")
        }
        if busy.contains(peer) { return "正在交换配置" }
        if let state = recovery[peer] { return state.detail }
        return devices.connected.contains(peer) ? "局域网已连接" : profile.waiting ? "等待设备上线" : "设备离线"
    }
    func canCancel(_ peer: String) -> Bool {
        busy.contains(peer) || devices.syncProgress[peer]?.complete == false || devices.syncReceiving[peer]?.complete == false || profiles.contains { $0.id == peer && ($0.waiting || $0.relayEnabled == true) }
    }
    private func credentialAccount(_ profile: SyncProfile) -> String { SyncCodec.hash(Data((devices.dataDirectory.path + profile.relayURL).utf8)) }
    private func queueReconcile() {
        guard !stopped, !reconcileQueued else { return }; reconcileQueued = true
        Task { [weak self] in guard let self else { return }; reconcileQueued = false; reconcile() }
    }
    private func reconcile() {
        guard !stopped else { return }
        for profile in profiles {
            let peer = profile.id
            guard devices.devices.contains(where: { $0.id == peer && $0.trusted }) else {
                if profile.relayEnabled == true || profile.waiting { cancel(peer) }
                continue
            }
            guard !profile.paused, devices.enabled, devices.listenPort > 0 else {
                if relays[peer] != nil || connecting[peer] != nil || timers[peer] != nil || busy.contains(peer) || directAttempts.contains(peer) {
                    stopRuntime(peer)
                    if recovery[peer]?.phase != .blocked { recovery[peer] = nil }
                }
                continue
            }
            guard availability == .ready, recovery[peer]?.phase != .blocked else { continue }
            if devices.connected.contains(peer) {
                directAttempts.remove(peer)
                manualAttempts.remove(peer)
                timers.removeValue(forKey: peer)?.cancel()
                if relays[peer] == nil, recovery[peer]?.phase == .connecting || recovery[peer]?.phase == .retrying {
                    recovery[peer] = nil
                }
                if relays[peer] != nil, recovery[peer]?.phase != .connected {
                    relayStatus = "已通过中转连接 · 对端 TLS 身份已验证"
                    recovery[peer] = SyncRecovery(phase: .connected, detail: relayStatus, attempt: recovery[peer]?.attempt ?? 0, connectedAt: Date())
                }
                if profile.waiting && timers[peer] == nil { exchange(peer) }
            } else if profile.relayEnabled == true || profile.waiting {
                guard relays[peer] == nil, connecting[peer] == nil, timers[peer] == nil,
                      !directAttempts.contains(peer), !busy.contains(peer) else { continue }
                let explicit = manualAttempts.remove(peer) != nil
                guard explicit || profile.automaticRecovery != false else {
                    recovery[peer] = SyncRecovery(phase: .blocked, detail: "自动恢复已关闭，可手动重试")
                    continue
                }
                if profile.relayEnabled == true {
                    startRecovery(profile)
                } else if let device = devices.devices.first(where: { $0.id == peer && $0.trusted }) {
                    directAttempts.insert(peer)
                    recovery[peer] = SyncRecovery(phase: .connecting, detail: "正在连接局域网设备…", attempt: recovery[peer]?.attempt ?? 0)
                    devices.connectDevice(device)
                }
            } else if recovery[peer]?.phase == .connected {
                recovery[peer] = nil
            }
        }
    }
    private func startRecovery(_ profile: SyncProfile) {
        let peer = profile.id, run = UUID(); generations[peer] = run
        recovery[peer] = SyncRecovery(phase: .connecting, detail: "正在连接公网中转…", attempt: recovery[peer]?.attempt ?? 0)
        connecting[peer] = Task { [weak self] in
            guard let self, !Task.isCancelled, generations[peer] == run else { return }
            defer { if generations[peer] == run { connecting[peer] = nil } }
            guard !stopped, availability == .ready, devices.enabled, devices.listenPort > 0,
                  profiles.contains(where: { $0.id == peer && !$0.paused && $0.relayEnabled == true }) else { return }
            do {
                let secret: String
                if let cached = credentials[peer] { secret = cached }
                else { secret = try credentialLookup(credentialAccount(profile)); credentials[peer] = secret }
                try await establishRelay(profile, credential: secret)
            } catch {
                guard generations[peer] == run, !Task.isCancelled else { return }
                failed(peer, error: error)
            }
        }
    }
    private func failed(_ peer: String, error: Error) {
        guard !stopped, let profile = profiles.first(where: { $0.id == peer }), !profile.paused else { return }
        if recovery[peer]?.phase == .blocked || recovery[peer]?.phase == .stopped || timers[peer] != nil { return }
        if busy.contains(peer) { history(peer, "失败", error.localizedDescription) }
        let stable = recovery[peer]?.connectedAt.map { Date().timeIntervalSince($0) >= 30 } ?? false
        // A productive session is not a series of consecutive failures. Short leases
        // should not cause exponentially longer gaps between successful segments.
        let madeProgress = devices.tasks.contains {
            $0.deviceID == peer && ($0.state == .transferring || $0.state == .verifying)
                && $0.completedBytes > ($0.resumedAt ?? 0)
        }
        let attempt = stable || madeProgress ? 1 : (recovery[peer]?.attempt ?? 0) + 1
        let retryable = SyncRecovery.canRetry(error) && profile.automaticRecovery != false && profile.relayEnabled == true
        stopRuntime(peer, interruption: retryable ? error : nil)
        guard devices.enabled, availability == .ready else { recovery[peer] = nil; return }
        guard SyncRecovery.canRetry(error), profile.automaticRecovery != false,
              profile.relayEnabled == true || profile.waiting else {
            recovery[peer] = SyncRecovery(phase: .blocked, detail: "需要处理或手动重试：" + SyncRecovery.message(error), attempt: attempt)
            relayStatus = recovery[peer]!.detail; return
        }
        let delay = max(0.01, retryDelay(attempt)), run = UUID(); generations[peer] = run
        recovery[peer] = SyncRecovery(phase: .retrying, detail: "等待重试 · 第 \(attempt) 次 · " + SyncRecovery.message(error), attempt: attempt, nextAttempt: Date().addingTimeInterval(delay))
        relayStatus = recovery[peer]!.detail
        timers[peer] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, generations[peer] == run else { return }
            timers[peer] = nil
            queueReconcile()
        }
    }
    private func stopBridge(_ peer: String) {
        let bridge = relays.removeValue(forKey: peer)
        devices.relayPeers.remove(peer); bridge?.stop()
    }
    private func stopRuntime(_ peer: String, interruption: Error? = nil) {
        if interruption == nil { devices.stopRelayContinuation(peer) }
        manualAttempts.remove(peer); directAttempts.remove(peer)
        generations[peer] = UUID(); jobIDs[peer] = nil
        timers.removeValue(forKey: peer)?.cancel(); connecting.removeValue(forKey: peer)?.cancel()
        jobs.removeValue(forKey: peer)?.cancel(); busy.remove(peer); progress[peer] = nil
        stopBridge(peer); devices.disconnect(peer, error: interruption ?? LANError.cancelled)
    }
    func suspendNetworking() {
        for peer in profiles.map(\.id) { stopRuntime(peer) }
        devices.stop()
    }
    func shutdown() {
        stopped = true
        settling?.cancel(); pathMonitor?.cancel(); observers.removeAll()
        for peer in profiles.map(\.id) { stopRuntime(peer) }
        _ = store.flush()
    }
    // Credential lookup is separate so tests exercise real sockets without writing secrets to Keychain.
    func establishRelay(_ profile: SyncProfile, credential: String) async throws {
        guard !stopped, availability == .ready, devices.enabled, devices.listenPort > 0, !devices.localID.isEmpty, !profile.paused,
              profiles.contains(where: { $0.id == profile.id && !$0.paused }),
              devices.devices.contains(where: { $0.id == profile.id && $0.trusted }) else { throw LANError.message("请先开启网络服务并启用已配对设备的同步方案。") }
        if devices.connected.contains(profile.id) { notice = "设备已经连接，无需重复连接。"; return }
        timers.removeValue(forKey: profile.id)?.cancel()
        directAttempts.remove(profile.id)
        stopBridge(profile.id); devices.disconnect(profile.id)
        recovery[profile.id] = SyncRecovery(phase: .connecting, detail: "正在连接公网中转…", attempt: recovery[profile.id]?.attempt ?? 0)
        let bridge = RelayBridge(peer: profile.id); relays[profile.id] = bridge
        bridge.renewalInterval = relayRenewalInterval
        devices.relayPeers.insert(profile.id)
        bridge.onClose = { [weak self, weak bridge] in
            guard let self, let bridge, relays[profile.id] === bridge else { return }
            devices.relayPeers.remove(profile.id)
        }
        bridge.onFailure = { [weak self, weak bridge] error in
            guard let self, let bridge, relays[profile.id] === bridge else { return }
            failed(profile.id, error: error)
        }
        bridge.onStatus = { [weak self, weak bridge] text in
            guard let self, let bridge, relays[profile.id] === bridge else { return }
            relayStatus = text
            if recovery[profile.id]?.phase == .connecting { recovery[profile.id]?.detail = text }
        }
        do {
            try await bridge.start(url: profile.relayURL, fingerprint: profile.relayFingerprint, token: credential, localID: devices.localID, localPort: devices.listenPort) { [weak self, weak bridge] port in
                guard let self, let bridge, relays[profile.id] === bridge else { return }
                devices.connect(LANAddress(host: "127.0.0.1", port: port), expectedID: profile.id)
            }
            guard relays[profile.id] === bridge else { throw CancellationError() }
        } catch {
            guard relays[profile.id] === bridge else { throw CancellationError() }
            stopBridge(profile.id); relayStatus = error.localizedDescription
            throw error
        }
    }
    func disconnectRelay() {
        // Legacy callers disconnect all; UI uses peer-scoped cancel.
        for peer in Set(relays.keys).union(profiles.filter { $0.relayEnabled == true }.map(\.id)) { cancel(peer) }
        relayStatus = "中转已断开"
    }
}
