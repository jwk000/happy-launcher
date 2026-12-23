// Built only by build.sh. Private, one-batch workspaces and synthetic data only.
import AppKit
import Foundation
import Darwin

@MainActor enum TransferProbe {
    private static let env = ProcessInfo.processInfo.environment
    private static let fault = env["HL_FAULT"] ?? ""
    private static let cut = Int64(env["HL_CUT"] ?? "") ?? Int64.max
    private static var fired = false
    private static var expiryCuts = Set([2, 8, 16].map { Int64($0) * 1024 * 1024 })
    private static var sync: SyncController?
    private static var bridge: RelayBridge?

    static func trace(_ frame: LANMessage) {
        if frame.kind == "ready" { print("SESSION", getpid(), frame.continuationID ?? "-") }
        if frame.kind == "accept" { print("ACCEPT", frame.offset ?? -1) }
        if ["chunk", "syncData"].contains(frame.kind), let offset = frame.offset, let count = frame.bytes?.count {
            print("CHUNK", offset, count)
        }
        if frame.kind == "complete" || (frame.kind == "syncAck" && frame.offset == nil) {
            print("COMPLETE", frame.transferID ?? "")
            if fault == "complete" { _exit(77) }
        }
        guard frame.kind == "ack" || (frame.kind == "syncAck" && frame.detail == nil),
              let count = frame.offset else { return }
        print("STORED", count)
        if fault == "expiry" {
            // The local server expires after fsync but before this ACK reaches the sender.
            if expiryCuts.remove(count) != nil {
                print("FAULT expiry", count)
                usleep(2_000_000)
            }
            return
        }
        guard count >= cut, !fired else { return }
        fired = true
        print("FAULT", fault, count)
        switch fault {
        case "crash": _exit(77)
        case "sleep":
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            raise(SIGSTOP)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        case "switch", "live":
            sync?.networkChanged(available: false)
            bridge?.stop()
        default: break
        }
    }

    static func run(_ store: WorkspaceStore) async {
        setbuf(stdout, nil)
        do {
            let root = AppPaths.dataDirectory
            guard root.lastPathComponent.hasPrefix("hl-probe-"), FileManager.default.fileExists(atPath: root.appendingPathComponent("fixture").path),
                  !store.isReadOnly else { throw LANError.message("Private fixture required") }
            let key = root.appendingPathComponent("identity.json")
            let identity: LANIdentityMaterial
            if FileManager.default.fileExists(atPath: key.path) {
                identity = try JSONDecoder().decode(LANIdentityMaterial.self, from: Data(contentsOf: key))
            } else {
                identity = try await LANIdentityMaterial.generate()
                try JSONEncoder().encode(identity).write(to: key, options: .withoutOverwriting)
            }
            print("IDENTITY", identity.fingerprint)
            guard let peer = env["HL_PEER"] else { exit(0) }
            guard peer.count == 64, peer.allSatisfy({ $0.isHexDigit }), peer != identity.fingerprint,
                  store.data.devices?.allSatisfy({ $0.id == peer }) ?? true else { throw LANError.message("Invalid peer") }
            let sender = env["HL_ROLE"] == "send"
            let devices = DeviceController(store: store, directory: root, identity: identity)
            let syncController = SyncController(store: store, devices: devices)
            sync = syncController
            syncController.monitorSystemEvents()
            let address = LANAddress(host: "127.0.0.1", port: UInt16(env["HL_PORT"] ?? "") ?? 1)
            store.update { $0.devices = [LANDevice(id: peer, name: "probe", address: address)] }
            let configTest = env["HL_CONFIG"] == "1"
            if configTest {
                syncController.addProfile(peer)
                if sender && store.data.notes.isEmpty {
                    store.update { $0.notes = [NoteDocument(title: "probe", text: String(repeating: "12345678", count: 720_000))] }
                }
                let key = store.data.notes.first.map { "note:" + $0.id }
                syncController.editProfile(peer) {
                    $0.paused = false
                    $0.receiveKinds = ["note"]
                    if let key { $0.keys = [key] }
                }
            }
            guard store.flush() else { throw LANError.message("Cannot persist fixture") }
            try await devices.start(port: 0, advertise: false)
            print("LISTEN", devices.listenPort, "PID", getpid())
            let renewing = env["HL_RENEW"] != nil
            if let configPath = env["HL_RELAY"] {
                struct Config: Decodable { let url, fingerprint, token: String }
                let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
                if renewing {
                    syncController.addProfile(peer)
                    syncController.editProfile(peer) {
                        $0.paused = false
                        $0.relayURL = config.url
                        $0.relayFingerprint = config.fingerprint
                        $0.automaticRecovery = true
                    }
                    syncController.relayRenewalInterval = .seconds(Double(env["HL_RENEW"]!)!)
                    syncController.enableRelay(peer, credential: config.token)
                } else {
                    let relay = RelayBridge(peer: peer)
                    bridge = relay
                    devices.relayPeers.insert(peer)
                    relay.onFailure = { print("RELAY_FAILURE", $0.localizedDescription) }
                    try await relay.start(url: config.url, fingerprint: config.fingerprint, token: config.token,
                                          localID: devices.localID, localPort: devices.listenPort) { port in
                        devices.connect(LANAddress(host: "127.0.0.1", port: port), expectedID: peer)
                    }
                }
                print("ROUTE relay")
            } else if sender {
                devices.connect(address, expectedID: peer)
                print("ROUTE local")
            }
            let end = Date().addingTimeInterval(120)
            while !devices.connected.contains(peer) {
                guard Date() < end else { throw LANError.message(devices.notice) }
                try await Task.sleep(for: .milliseconds(20))
            }
            if configTest {
                if sender {
                    let data = try syncController.makeBatch(for: peer)
                    print("SNAPSHOT", data.count, SyncCodec.hash(data))
                    do {
                        _ = try await devices.sendConfiguration(data, to: peer)
                        print("CONFIRMED", devices.syncProgress[peer]?.resumedAt ?? -1)
                    } catch { print("INTERRUPTED", error.localizedDescription); exit(78) }
                } else {
                    while devices.connected.contains(peer) {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let pending = syncController.state.pending
                    guard pending.count == 1, syncController.state.receivedBatchIDs.count == 1,
                          store.data.notes.isEmpty else { throw LANError.message("Unexpected pending state") }
                    let bytes = try SyncCodec.encode(pending[0].batch)
                    print("PENDING", bytes.count, SyncCodec.hash(bytes))
                }
                exit(0)
            }
            if sender {
                if let previous = devices.tasks.first(where: { $0.outgoing && $0.canResume }) {
                    devices.retry(previous)
                } else {
                    let source = try FileReference(url: root.appendingPathComponent("source.bin"))
                    guard devices.history.isEmpty, devices.sendFiles([source], to: peer) else { throw LANError.message("Unexpected new job") }
                }
            }
            var observedStop: Int64?
            var prompts = 0
            var rerouted = false
            var started = sender
            let ready = Date()
            while true {
                if !sender, let offer = devices.receiveRequests.first {
                    prompts += 1
                    print("CONSENT", prompts)
                    guard !renewing || prompts == 1 else { throw LANError.message("Unexpected repeated consent") }
                    guard offer.message.files?.count == 1, offer.message.files?.first?.name == "source.bin",
                          offer.message.files?.first?.sha256 == env["HL_SHA256"] else { throw LANError.message("Unexpected manifest") }
                    started = true
                    await devices.respondToReceive(offer, destination: root.appendingPathComponent("inbox"))
                }
                if started, let job = devices.tasks.first, job.state.terminal {
                    if let action = env["HL_ACTION"] {
                        if observedStop == nil, devices.isRenewing(job) {
                            observedStop = job.completedBytes
                            if action == "pause" && !sender { devices.pauseTransfer(job.id) }
                            if action == "cancel" && sender { devices.cancelTransfer(job.id) }
                        }
                        if let before = observedStop, devices.connected.contains(peer), !devices.isRenewing(job) {
                            try await Task.sleep(for: .seconds(1))
                            guard let final = devices.jobs[job.id], final.state.terminal,
                                  (action == "pause" ? final.state == (sender ? .failed : .paused) : final.state == .cancelled),
                                  final.completedBytes == before, devices.receiveRequests.isEmpty,
                                  devices.relayContinuations.isEmpty else { throw LANError.message("Stop was overridden") }
                            print("STOPPED", action, before)
                            exit(0)
                        }
                        guard Date().timeIntervalSince(ready) < 30 else { throw LANError.message("Stop test timed out") }
                        try await Task.sleep(for: .milliseconds(15))
                        continue
                    }
                    if renewing && devices.isRenewing(job) {
                        guard Date().timeIntervalSince(ready) < 900 else { throw LANError.message("Renewal timed out") }
                        try await Task.sleep(for: .milliseconds(40))
                        continue
                    }
                    print("RESULT", job.id, job.state.rawValue, job.completedBytes, job.resumedAt ?? -1, job.detail)
                    if job.canResume, !rerouted, env["HL_LIVE"] == "1" {
                        rerouted = true
                        bridge?.stop()
                        devices.relayPeers.remove(peer)
                        syncController.networkChanged(available: true)
                        try await Task.sleep(for: .milliseconds(1000))
                        guard syncController.availability == .ready else { throw LANError.message("Network did not settle") }
                        if sender { devices.connect(address, expectedID: peer) }
                        let deadline = Date().addingTimeInterval(20)
                        while !devices.connected.contains(peer) {
                            guard Date() < deadline else { throw LANError.message("Direct reconnect failed") }
                            try await Task.sleep(for: .milliseconds(20))
                        }
                        print("REROUTE direct", getpid())
                        started = sender
                        if sender { devices.retry(job) }
                        continue
                    }
                    if job.state == .completed && !sender { try await Task.sleep(for: .milliseconds(500)) }
                    exit(job.state == .completed ? 0 : 78)
                }
                if !devices.connected.contains(peer) && !started {
                    if devices.history.first?.state == .completed { print("RECEIPT"); exit(0) }
                    throw LANError.message(devices.notice)
                }
                if !started && Date().timeIntervalSince(ready) > 600 { throw LANError.message("No offer") }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch { print("ERROR", error.localizedDescription); exit(1) }
    }
}
