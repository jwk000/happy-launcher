import XCTest
import AppKit
import Combine
@testable import HappyLauncher

@MainActor
final class SyncTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncher-Sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    private func controller(_ root: URL, peer: String) -> SyncController {
        let store = WorkspaceStore(directory: root)
        let device = DeviceController(store: store, directory: root)
        store.update { $0.devices = [LANDevice(id: peer, name: peer, address: LANAddress(host: "127.0.0.1"))] }
        let sync = SyncController(store: store, devices: device); sync.addProfile(peer)
        sync.editProfile(peer) { $0.paused = false; $0.receiveKinds = Set(SyncKind.allCases.map(\.rawValue)) }
        return sync
    }
    private func send(_ from: SyncController, to: SyncController, sender: String, receiver: String, review: Bool = true) throws {
        let bytes = try from.makeBatch(for: receiver)
        try to.receive(bytes, from: sender)
        if review, let pending = to.state.pending.last { try to.review(pending) }
    }
    func testConcurrentEditsDeleteConflictResolutionAndDuplicateDelivery() throws {
        let root = try directory(), a = controller(root.appendingPathComponent("a"), peer: "b"), b = controller(root.appendingPathComponent("b"), peer: "a")
        let note = NoteDocument(title: "shared", text: "base")
        a.store.update { $0.notes = [note] }; a.editProfile("b") { $0.keys = ["note:" + note.id] }
        try send(a, to: b, sender: "a", receiver: "b")
        XCTAssertEqual(b.store.data.notes, [note])
        a.store.update { $0.notes[0].text = "left" }; b.store.update { $0.notes[0].text = "right" }
        let bytes = try a.makeBatch(for: "b")
        try b.receive(bytes, from: "a"); try b.receive(bytes, from: "a")
        XCTAssertEqual(b.state.pending.count, 1)
        try b.review(b.state.pending[0])
        XCTAssertEqual(b.store.data.notes[0].text, "right")
        let key = "note:" + note.id, heads = try XCTUnwrap(b.conflicts[key]); XCTAssertEqual(heads.count, 2)
        try b.resolve(key: key, choosing: heads[0].id, mergedText: "left + right", expectedHeads: Set(heads.map(\.id)))
        try send(b, to: a, sender: "b", receiver: "a")
        XCTAssertEqual(a.store.data.notes[0].text, "left + right"); XCTAssertTrue(a.conflicts.isEmpty)
        a.store.update { $0.notes.removeAll() }; b.store.update { $0.notes[0].text = "edited after merge" }
        try send(a, to: b, sender: "a", receiver: "b")
        let deleted = try XCTUnwrap(b.conflicts[key]?.first { $0.payload == nil })
        XCTAssertEqual(b.store.data.notes[0].text, "edited after merge")
        try b.resolve(key: key, choosing: deleted.id, expectedHeads: Set(b.conflicts[key]!.map(\.id)))
        try send(b, to: a, sender: "b", receiver: "a")
        XCTAssertTrue(a.store.data.notes.isEmpty); XCTAssertTrue(b.store.data.notes.isEmpty)
        XCTAssertGreaterThan(b.state.revisions.count, 6)
    }
    func testReviewRechecksLocalEditsAndSurvivesRestart() throws {
        let root = try directory(), a = controller(root.appendingPathComponent("a"), peer: "b"), b = controller(root.appendingPathComponent("b"), peer: "a")
        let note = NoteDocument(title: "persist", text: "base")
        a.store.update { $0.notes = [note] }; a.editProfile("b") { $0.keys = ["note:" + note.id] }
        try send(a, to: b, sender: "a", receiver: "b")
        a.store.update { $0.notes[0].text = "remote" }
        try send(a, to: b, sender: "a", receiver: "b", review: false)
        XCTAssertEqual(b.store.data.notes[0].text, "base")
        b.store.update { $0.notes[0].text = "draft while reviewing" }; XCTAssertTrue(b.store.flush())
        let reopened = WorkspaceStore(directory: root.appendingPathComponent("b"))
        XCTAssertEqual(reopened.data.syncState?.pending.count, 1)
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes[0].text, "draft while reviewing")
        XCTAssertEqual(b.conflicts.count, 1)
    }
    func testScopeAndPortablePathsCredentialsAndCommandTrust() throws {
        let root = try directory(), a = controller(root.appendingPathComponent("a"), peer: "b"), b = controller(root.appendingPathComponent("b"), peer: "a")
        let file = root.appendingPathComponent("source"); try Data("file".utf8).write(to: file)
        let ref = try FileReference(url: file)
        let command = LauncherCommand(id: "cmd", name: "cmd", script: "echo safe", workingDirectory: root.path, environment: ["SECRET": "must-stay-local"], parameters: [CommandParameter(name: "secret", type: .password, defaultValue: "private-password-value")])
        a.store.update {
            $0.syncedCommands = [command]
            $0.favorites = [Favorite(id: "fav", title: "file", location: file.path, isWeb: false, bookmark: ref.bookmark)]
            $0.projects = [ProjectEntry(id: "project", title: "project", resource: ref)]
            $0.repositories = [GitRepository(id: "repo", title: "repo", resource: ref)]
            $0.clips = [ClipboardEntry(title: "automatic", text: "secret-history", automatic: true), ClipboardEntry(id: "clip", title: "retained", text: "selected", retained: true)]
        }
        a.editProfile("b") { $0.keys = ["command:cmd", "favorite:fav", "project:project", "git:repo", "clip:clip"] }
        let bytes = try a.makeBatch(for: "b"), batch = try JSONDecoder().decode(SyncBatch.self, from: bytes)
        let payloads = batch.revisions.compactMap(\.payload).map { String(decoding: $0, as: UTF8.self) }.joined()
        for secret in ["must-stay-local", "secret-history", root.path, "private-password-value"] { XCTAssertFalse(payloads.contains(secret), secret) }
        XCTAssertThrowsError(try b.receive(bytes, from: "unknown"))
        b.editProfile("a") { $0.receiveKinds = ["note"] }; XCTAssertThrowsError(try b.receive(bytes, from: "a"))
        b.editProfile("a") { $0.receiveKinds = Set(SyncKind.allCases.map(\.rawValue)) }
        try b.receive(bytes, from: "a"); try b.review(b.state.pending[0])
        XCTAssertEqual(b.store.data.favorites[0].location, ""); XCTAssertNil(b.store.data.favorites[0].bookmark)
        XCTAssertEqual(b.store.data.projects?.first?.resource?.location, "")
        XCTAssertNil(b.store.data.syncedCommands?.first?.environment)
        XCTAssertTrue(b.state.foreignCommands.contains("cmd")); XCTAssertTrue(b.state.executionApprovals.isEmpty)
        XCTAssertThrowsError(try b.store.data.favorites[0].resolvedURL())
    }
    func testLayoutDependencyAndAtomicInvalidBatch() throws {
        let root = try directory(), a = controller(root.appendingPathComponent("a"), peer: "b"), b = controller(root.appendingPathComponent("b"), peer: "a")
        let note = NoteDocument(title: "layout", text: "body"), space = a.store.data.workspaces[0]
        a.store.update { $0.notes = [note]; $0.cards = [CardPlacement(kind: "note", sourceID: note.id, workspaceID: space.id, group: space.groups[0], size: .large)] }
        a.editProfile("b") { $0.keys = ["layout:" + space.id] }
        XCTAssertThrowsError(try a.makeBatch(for: "b")); a.includeDependencies("b")
        try send(a, to: b, sender: "a", receiver: "b")
        XCTAssertEqual(b.store.data.cards.first?.sourceID, note.id)
        XCTAssertEqual(b.store.data.notes.first, note)
        let before = b.store.data
        let invalid = SyncRevision.make(key: "note:bad-id", parents: [], author: "a", payload: try SyncCodec.encode(note))
        try b.receive(SyncCodec.encode(SyncBatch(revisions: [invalid])), from: "a")
        XCTAssertThrowsError(try b.review(b.state.pending[0])); XCTAssertEqual(b.store.data.notes, before.notes)
        XCTAssertEqual(b.state.pending.count, 1)
        var damaged = invalid; damaged.payload = Data("changed".utf8)
        XCTAssertThrowsError(try SyncCodec.validate(SyncBatch(revisions: [damaged])))
        let missing = SyncRevision.make(key: "note:x", parents: ["absent"], author: "a", payload: nil)
        XCTAssertThrowsError(try SyncCodec.validate(SyncBatch(revisions: [missing])))
    }
    func testUnsupportedSchemaPreservedAndStaleResolutionRejected() throws {
        let root = try directory(), b = controller(root, peer: "a")
        var revision = SyncRevision.make(key: "note:future", parents: [], author: "a", payload: Data("{\"future\":true}".utf8))
        revision.schema = 99; revision.id = revision.digest
        try b.receive(SyncCodec.encode(SyncBatch(revisions: [revision])), from: "a"); try b.review(b.state.pending[0])
        XCTAssertEqual(b.state.revisions[revision.id], revision); XCTAssertTrue(b.store.data.notes.isEmpty)
        XCTAssertThrowsError(try b.resolve(key: revision.key, choosing: revision.id, expectedHeads: []))
        b.store.update { $0.notes.append(NoteDocument(title: "new")) }
        XCTAssertEqual(b.state.revisions[revision.id]?.payload, revision.payload)
    }
    func testV6MigrationPreservesCommandsAndAtomicRevisionSnapshot() throws {
        let root = try directory(), database = try WorkspaceDatabase(directory: root)
        var old = WorkspaceData(); old.version = 6; old.notes = [NoteDocument(title: "legacy", text: "unchanged")]
        try database.save(old)
        let store = WorkspaceStore(directory: root)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion); XCTAssertEqual(store.data.notes, old.notes)
        let backup = try VaultRecord(root.appendingPathComponent("workspace-v6-backup.json")).read()
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceData.self, from: backup), old)
        _ = SyncController(store: store, devices: DeviceController(store: store, directory: root))
        store.update { $0.notes[0].text = "saved with revision" }; XCTAssertTrue(store.flush())
        let reopened = WorkspaceStore(directory: root)
        let key = "note:" + old.notes[0].id, revision = try XCTUnwrap(reopened.data.syncState?.applied[key])
        let payload = try XCTUnwrap(reopened.data.syncState?.revisions[revision]?.payload)
        XCTAssertEqual(try JSONDecoder().decode(NoteDocument.self, from: payload), reopened.data.notes[0])
    }
    func testClockSkewIndependentChangesAndConflictFixture() throws {
        let root = try directory(), a = controller(root.appendingPathComponent("a"), peer: "b"), b = controller(root.appendingPathComponent("b"), peer: "a")
        let note = NoteDocument(title: "JSON 配置", text: "{\"theme\":\"dark\"}", jsonMode: true)
        a.store.update { $0.notes = [note] }; a.editProfile("b") { $0.keys = ["note:" + note.id] }
        try send(a, to: b, sender: "a", receiver: "b")
        let key = "note:" + note.id, parent = try XCTUnwrap(a.state.applied[key])
        var future = SyncRevision.make(key: key, parents: [parent], author: "remote", payload: try SyncCodec.encode(NoteDocument(id: note.id, title: note.title, text: "{\"theme\":\"light\"}", jsonMode: true)))
        future.date = Date(timeIntervalSince1970: 0); future.id = future.digest
        b.store.update { $0.notes[0].text = "{\"theme\":\"blue\"}" }
        let batch = SyncBatch(revisions: [try XCTUnwrap(a.state.revisions[parent]), future])
        try b.receive(SyncCodec.encode(batch), from: "a"); try b.review(b.state.pending[0])
        XCTAssertEqual(b.store.data.notes[0].text, "{\"theme\":\"blue\"}"); XCTAssertEqual(b.conflicts[key]?.count, 2)
        let independent = NoteDocument(title: "独立便签", text: "不同对象可以合并")
        a.store.update { $0.notes.append(independent) }; a.editProfile("b") { $0.keys.insert("note:" + independent.id) }
        try send(a, to: b, sender: "a", receiver: "b", review: false)
        XCTAssertEqual(b.state.pending.count, 1)
        if let path = ProcessInfo.processInfo.environment["HAPPY_SYNC_UI_FIXTURE"] {
            var value = b.store.data
            value.devices?[0].name = "书房 Mac · 验收设备"
            value.cards.append(CardPlacement(kind: "sync", sourceID: "a", workspaceID: value.workspaces[0].id, group: value.workspaces[0].groups[0], size: .medium))
            value.syncedCommands = [LauncherCommand(id: "sample", name: "验收命令", script: "printf ready")]
            value.importedCommands = true; value.lanSettings = LANSettings()
            let target = URL(fileURLWithPath: path)
            try WorkspaceDatabase(directory: target).save(value)
        }
        try b.review(b.state.pending[0]); XCTAssertTrue(b.store.data.notes.contains { $0.id == independent.id })
        XCTAssertEqual(b.conflicts[key]?.count, 2)
    }
    private func wait(_ description: String, timeout: TimeInterval = 15, _ condition: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(30)) }
        guard condition() else { XCTFail(description); throw LANError.message(description) }
    }
    private func livePeers() async throws -> (SyncController, SyncController, URL) {
        let root = try directory()
        func peer(_ name: String) async throws -> SyncController {
            let path = root.appendingPathComponent(name), store = WorkspaceStore(directory: root.appendingPathComponent(name))
            let device = DeviceController(store: store, directory: path, identity: try await LANIdentityMaterial.generate())
            try await device.start(port: 0, advertise: false)
            addTeardownBlock { await MainActor.run { device.stop() } }
            return SyncController(store: store, devices: device)
        }
        let a = try await peer("a"), b = try await peer("b")
        b.devices.beginPairing(); a.devices.connect(LANAddress(host: "127.0.0.1", port: b.devices.listenPort), pairing: true)
        try await wait("pair prompts") { !a.devices.pairRequests.isEmpty && !b.devices.pairRequests.isEmpty }
        a.devices.confirmPair(a.devices.pairRequests[0], accept: true); b.devices.confirmPair(b.devices.pairRequests[0], accept: true)
        try await wait("paired") { a.devices.connected.contains(b.devices.localID) && b.devices.connected.contains(a.devices.localID) }
        for (local, remote) in [(a,b),(b,a)] {
            local.addProfile(remote.devices.localID)
            local.editProfile(remote.devices.localID) { $0.paused = false; $0.receiveKinds = ["note"] }
        }
        return (a,b,root)
    }
    func testPullDuringSendSharesConfirmedSnapshot() async throws {
        let (a,b,_) = try await livePeers()
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        let note = NoteDocument(title: "overlap", text: String(repeating: "sync", count: 500000))
        a.store.update { $0.notes = [note] }
        a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        let data = try a.makeBatch(for: peer)
        var pull: Task<Void, Error>?
        _ = try await a.devices.sendConfiguration(data, to: peer) { fraction in
            if pull == nil && fraction < 1 {
                pull = Task { try await b.devices.requestConfiguration(from: a.devices.localID) }
            }
        }
        let request = try XCTUnwrap(pull)
        try await request.value
        XCTAssertEqual(b.state.pending.count, 1)
        XCTAssertEqual(a.devices.syncProgress[peer]?.resumedAt, 0)
        XCTAssertTrue(a.devices.connected.contains(peer))
    }

    func testPullResumesAfterReceiverPauseAndRejectReleasesReceipt() async throws {
        let (a,b,_) = try await livePeers()
        defer { a.shutdown(); b.shutdown() }
        let aid = a.devices.localID, bid = b.devices.localID
        let note = NoteDocument(title: "pull", text: String(repeating: "abcdef", count: 95000))
        b.store.update { $0.notes = [note] }
        b.editProfile(aid) { $0.keys = ["note:" + note.id] }
        let url = SyncCheckpoint.url(a.devices.dataDirectory, peer: bid)
        var interrupted = false
        let observer = a.devices.$syncReceiving.sink { states in
            guard !interrupted, let status = states[bid], status.confirmed > 0 else { return }
            interrupted = true
            Task { @MainActor in a.pause(bid, true) }
        }
        defer { observer.cancel() }
        do { try await a.devices.requestConfiguration(from: bid); XCTFail("pull must stop") } catch {}
        try await wait("both disconnected") { a.devices.connected.isEmpty && b.devices.connected.isEmpty && !b.devices.hasActiveSync }
        let saved = try VaultRecord(url).read().count - 64
        XCTAssertGreaterThan(saved, 0)
        XCTAssertEqual(a.devices.syncReceiving[bid]?.confirmed, saved)
        XCTAssertTrue(a.state.pending.isEmpty)
        a.devices.stop()
        try await a.devices.start(port: 0, advertise: false)
        XCTAssertTrue(a.profiles[0].paused)
        a.pause(bid, false)
        a.devices.connectDevice(try XCTUnwrap(a.devices.devices.first))
        try await wait("reconnected") { a.devices.connected.contains(bid) && b.devices.connected.contains(aid) }
        try await a.devices.requestConfiguration(from: bid)
        XCTAssertEqual(b.devices.syncProgress[aid]?.resumedAt, saved)
        XCTAssertEqual(a.devices.syncReceiving[bid]?.resumedAt, saved)
        XCTAssertFalse(VaultRecord(url).exists())
        let pending = try XCTUnwrap(a.state.pending.first)
        XCTAssertEqual(WorkspaceStore(directory: a.devices.dataDirectory).data.syncState?.receipts?[bid]?.batch, pending.id)
        a.reject(pending)
        try await a.devices.requestConfiguration(from: bid)
        XCTAssertEqual(b.devices.syncProgress[aid]?.resumedAt, 0)
        XCTAssertEqual(a.state.pending.map(\.id), [pending.id])
    }

    func testChangedOrCorruptSyncPrefixRestartsAndCancelClearsCache() async throws {
        let (a,b,_) = try await livePeers()
        defer { a.shutdown(); b.shutdown() }
        let aid = a.devices.localID, bid = b.devices.localID
        let note = NoteDocument(title: "prefix", text: String(repeating: "abc", count: 60000))
        a.store.update { $0.notes = [note] }
        a.editProfile(bid) { $0.keys = ["note:" + note.id] }
        let url = SyncCheckpoint.url(b.devices.dataDirectory, peer: aid)
        for index in 0..<2 {
            a.store.update { $0.notes[0].title = "prefix-\(index)" }
            let data = try a.makeBatch(for: bid)
            let buffer = try SyncCheckpoint(id: "test", size: data.count, digest: index == 0 ? SyncCodec.hash(data) : String(repeating: "a", count: 64), committed: false, url: url)
            try buffer.append(Data(repeating: 42, count: 100_000))
            _ = try await a.devices.sendConfiguration(data, to: bid)
            XCTAssertEqual(a.devices.syncProgress[bid]?.resumedAt, 0)
            XCTAssertEqual(b.state.pending.count, index + 1)
            XCTAssertFalse(VaultRecord(url).exists())
        }
        let cache = try SyncCheckpoint(id: "test", size: 80, digest: String(repeating: "b", count: 64), committed: false, url: url)
        try cache.append(Data([1,2,3]))
        b.cancel(aid)
        XCTAssertFalse(VaultRecord(url).exists())
        XCTAssertNil(b.devices.syncReceiving[aid])
        XCTAssertFalse(b.profiles[0].waiting)
        XCTAssertEqual(b.state.pending.count, 2)
    }

    func testRealTLSConfigurationExchangeAndPause() async throws {
        let (a,b,_) = try await livePeers()
        let note = NoteDocument(title: "wire", text: String(repeating: "配置同步数据", count: 20000))
        a.store.update { $0.notes = [note] }; a.editProfile(b.devices.localID) { $0.keys = ["note:" + note.id] }
        a.synchronize(b.devices.localID)
        try await wait("sync received", timeout: 25) { !a.busy.contains(b.devices.localID) && b.state.pending.count == 1 }
        XCTAssertTrue(b.store.data.notes.isEmpty); try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes[0], note)
        b.pause(a.devices.localID, true)
        try await wait("paused connection closed") { a.devices.connected.isEmpty }
        XCTAssertTrue(b.state.profiles[0].paused)
    }
    private func relayConfiguration() throws -> (url: String, token: String, fingerprint: String) {
        let environment = ProcessInfo.processInfo.environment
        let url: String, token: String, fingerprint: String
        if let publicURL = environment["HAPPY_SYNC_TEST_RELAY"] {
            url = publicURL; token = environment["HAPPY_SYNC_TEST_TOKEN"] ?? ""; fingerprint = environment["HAPPY_SYNC_TEST_PIN"] ?? ""
        } else {
            token = String(repeating: "test-only-relay-token-", count: 3); fingerprint = ""
            let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("relay/server.py").path, "--local-test", "--host", "127.0.0.1", "--port", "0"]
            var env = environment; env["HAPPY_RELAY_TOKEN"] = token; p.environment = env; p.standardOutput = pipe; p.standardError = pipe
            try p.run()
            addTeardownBlock { if p.isRunning { p.terminate() } }
            let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            let port = try XCTUnwrap(line.components(separatedBy: "port ").last?.components(separatedBy: ";").first.flatMap(UInt16.init))
            url = "tcp://127.0.0.1:\(port)"
        }
        return (url, token, fingerprint)
    }
    func testRealRelayCarriesEndToEndTLSConfiguration() async throws {
        let (a,b,_) = try await livePeers()
        a.devices.disconnect(b.devices.localID)
        try await wait("disconnect direct") { a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        let (url, token, fingerprint) = try relayConfiguration()
        let left = RelayBridge(peer: b.devices.localID), right = RelayBridge(peer: a.devices.localID)
        defer { left.stop(); right.stop() }
        async let startA: Void = left.start(url: url, fingerprint: fingerprint, token: token, localID: a.devices.localID, localPort: a.devices.listenPort) { port in a.devices.connect(LANAddress(host: "127.0.0.1", port: port), expectedID: b.devices.localID) }
        async let startB: Void = right.start(url: url, fingerprint: fingerprint, token: token, localID: b.devices.localID, localPort: b.devices.listenPort) { port in b.devices.connect(LANAddress(host: "127.0.0.1", port: port), expectedID: a.devices.localID) }
        _ = try await (startA, startB)
        try await wait("TLS established through relay", timeout: 25) { a.devices.connected.contains(b.devices.localID) && b.devices.connected.contains(a.devices.localID) }
        let note = NoteDocument(title: "relay", text: "end-to-end encrypted configuration")
        a.store.update { $0.notes = [note] }; a.editProfile(b.devices.localID) { $0.keys = ["note:" + note.id] }
        a.synchronize(b.devices.localID)
        try await wait("relay sync received", timeout: 25) { !a.busy.contains(b.devices.localID) && b.state.pending.count == 1 }
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes[0], note)
    }
    func testRelaySyncConflictDisconnectRetryAndReconnect() async throws {
        let (a, b, root) = try await livePeers()
        let config = try relayConfiguration()
        let aid = a.devices.localID, bid = b.devices.localID
        a.devices.endPairing(); b.devices.endPairing()
        a.devices.disconnect(bid)
        try await wait("close initial direct connection") { a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        for (local, remote) in [(a,b), (b,a)] {
            local.editProfile(remote.devices.localID) { $0.relayURL = config.url; $0.relayFingerprint = config.fingerprint }
            // No direct connection is possible in this scenario; all post-pairing traffic must use the relay.
            local.store.update { $0.devices?[0].address = LANAddress(host: "127.0.0.1", port: 1) }
        }
        func reconnect() async throws {
            let ap = try XCTUnwrap(a.profiles.first), bp = try XCTUnwrap(b.profiles.first)
            async let left: Void = a.establishRelay(ap, credential: config.token)
            async let right: Void = b.establishRelay(bp, credential: config.token)
            _ = try await (left, right)
            try await wait("mutual TLS reconnect over relay", timeout: 25) { a.devices.connected.contains(bid) && b.devices.connected.contains(aid) }
            XCTAssertTrue(a.devices.pairRequests.isEmpty); XCTAssertTrue(b.devices.pairRequests.isEmpty)
            XCTAssertEqual(a.devices.devices[0].address.port, 1, "Relay loopback endpoint must not overwrite the direct address")
            XCTAssertEqual(b.devices.devices[0].address.port, 1)
        }
        func exchange(_ from: SyncController, _ to: SyncController) async throws {
            let previous = from.state.history.count
            from.synchronize(to.devices.localID)
            try await wait("bidirectional exchange committed", timeout: 35) { !from.busy.contains(to.devices.localID) && from.state.history.count > previous }
            XCTAssertEqual(from.state.history.first?.result, "已交换待审核", from.notice)
        }
        func reviewAll(_ value: SyncController) throws { for pending in value.state.pending { try value.review(pending) } }
        try await reconnect()
        defer { a.disconnectRelay(); b.disconnectRelay() }
        let shared = NoteDocument(title: "公网共同配置", text: "base")
        let independent = NoteDocument(title: "另一端配置", text: "independent")
        let secret = NoteDocument(title: "不在范围", text: "must remain local")
        let key = "note:" + shared.id
        a.store.update { $0.notes = [shared, secret] }; a.editProfile(bid) { $0.keys = [key] }
        b.store.update { $0.notes = [independent] }; b.editProfile(aid) { $0.keys = ["note:" + independent.id] }
        try await exchange(a, b)
        XCTAssertEqual(a.state.pending.count, 1); XCTAssertEqual(b.state.pending.count, 1)
        XCTAssertFalse(b.store.data.notes.contains { $0.id == shared.id }, "Review is required")
        try reviewAll(a); try reviewAll(b)
        XCTAssertFalse(b.store.data.notes.contains { $0.id == secret.id })
        print("RELAY_ACCEPTANCE initial_exchange scope_and_review=passed")

        // Concurrent offline edits must survive reconnect without timestamp-based overwrite.
        a.disconnectRelay()
        try await wait("both endpoints notice disconnect") { a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        b.disconnectRelay()
        a.store.update { $0.notes[$0.notes.firstIndex { $0.id == shared.id }!].text = "left offline edit" }
        b.store.update { $0.notes[$0.notes.firstIndex { $0.id == shared.id }!].text = "right offline edit" }
        try await reconnect(); try await exchange(a, b); try reviewAll(a); try reviewAll(b)
        XCTAssertEqual(a.conflicts[key]?.count, 2); XCTAssertEqual(b.conflicts[key]?.count, 2)
        XCTAssertEqual(a.store.data.notes.first { $0.id == shared.id }?.text, "left offline edit")
        XCTAssertEqual(b.store.data.notes.first { $0.id == shared.id }?.text, "right offline edit")
        let heads = try XCTUnwrap(b.conflicts[key])
        try b.resolve(key: key, choosing: heads[0].id, mergedText: "merged offline edits", expectedHeads: Set(heads.map(\.id)))
        try await exchange(b, a); try reviewAll(a); try reviewAll(b)
        XCTAssertTrue(a.conflicts.isEmpty); XCTAssertTrue(b.conflicts.isEmpty)
        XCTAssertEqual(a.store.data.notes.first { $0.id == shared.id }?.text, "merged offline edits")
        print("RELAY_ACCEPTANCE offline_conflict_merge_and_resync=passed")

        a.store.update { $0.notes.removeAll { $0.id == shared.id } }
        b.store.update { $0.notes[$0.notes.firstIndex { $0.id == shared.id }!].text = "keep edited object" }
        try await exchange(a, b); try reviewAll(a); try reviewAll(b)
        let deletionHeads = try XCTUnwrap(b.conflicts[key])
        XCTAssertTrue(deletionHeads.contains { $0.payload == nil })
        let restore = try XCTUnwrap(deletionHeads.first { $0.payload != nil })
        try b.resolve(key: key, choosing: restore.id, expectedHeads: Set(deletionHeads.map(\.id)))
        try await exchange(b, a); try reviewAll(a); try reviewAll(b)
        XCTAssertEqual(a.store.data.notes.first { $0.id == shared.id }?.text, "keep edited object")
        XCTAssertTrue(a.conflicts.isEmpty); XCTAssertTrue(b.conflicts.isEmpty)
        print("RELAY_ACCEPTANCE delete_edit_conflict_restore=passed")

        // Break a real multi-chunk transfer after the receiving endpoint acknowledges its first chunk.
        let large = NoteDocument(title: "中断恢复", text: String(repeating: "断线重连测试", count: 70000))
        a.store.update { $0.notes.append(large) }; a.editProfile(bid) { $0.keys.insert("note:" + large.id) }
        let previousExchange = a.profiles[0].lastExchange
        var interrupted = false
        let progressObserver = a.$progress.sink { values in
            guard !interrupted, let value = values[bid], value > 0, value < 1 else { return }
            interrupted = true; a.devices.disconnect(bid, error: LANError.transient("测试：网络中断"))
        }
        defer { progressObserver.cancel() }
        a.synchronize(bid)
        try await wait("transfer has partial acknowledged progress", timeout: 20) { interrupted }
        progressObserver.cancel()
        try await wait("interrupted transfer cleaned", timeout: 20) { !a.busy.contains(bid) && !a.devices.hasActiveSync && !b.devices.hasActiveSync && b.devices.connected.isEmpty }
        XCTAssertEqual(a.state.history.first?.result, "失败")
        XCTAssertEqual(a.profiles[0].lastExchange, previousExchange, "A partial exchange is not successful")
        XCTAssertTrue(b.state.pending.isEmpty); XCTAssertFalse(b.store.data.notes.contains { $0.id == large.id })
        b.disconnectRelay()
        a.synchronize(bid)
        XCTAssertTrue(a.profiles[0].waiting)
        XCTAssertTrue(a.store.flush())
        XCTAssertTrue(WorkspaceStore(directory: root.appendingPathComponent("a")).data.syncState?.profiles[0].waiting == true)
        try await reconnect()
        try await wait("queued retry completes after reconnect", timeout: 40) { !a.busy.contains(bid) && b.state.pending.count == 1 }
        XCTAssertEqual(a.state.history.first?.result, "已交换待审核")
        try reviewAll(b); try reviewAll(a)
        XCTAssertEqual(b.store.data.notes.first { $0.id == large.id }, large)
        XCTAssertEqual(b.store.data.notes.filter { $0.id == large.id }.count, 1)
        print("RELAY_ACCEPTANCE partial_disconnect_cleanup_queued_retry=passed")

        // A second exchange is idempotent, and persisted data still contains the resolution and original revisions.
        let revisions = b.state.revisions.count
        try await exchange(a, b)
        XCTAssertTrue(a.state.pending.isEmpty); XCTAssertTrue(b.state.pending.isEmpty)
        XCTAssertEqual(b.state.revisions.count, revisions)
        XCTAssertTrue(b.store.flush())
        let reopened = WorkspaceStore(directory: root.appendingPathComponent("b"))
        XCTAssertEqual(reopened.data.notes.first { $0.id == large.id }, large)
        XCTAssertTrue(reopened.data.syncState?.history.contains { $0.result == "冲突已处理" } == true)
        print("RELAY_ACCEPTANCE duplicate_and_persistence=passed")
    }

    func testRelayWaitingCancellationAndImmediateReplacement() async throws {
        let (a,b,_) = try await livePeers(), config = try relayConfiguration()
        a.devices.disconnect(b.devices.localID)
        try await wait("direct disconnected") { a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        for (local, remote) in [(a,b),(b,a)] {
            local.editProfile(remote.devices.localID) { $0.relayURL = config.url; $0.relayFingerprint = config.fingerprint }
        }
        let ap = try XCTUnwrap(a.profiles.first), bp = try XCTUnwrap(b.profiles.first)
        let waiting = Task { try await a.establishRelay(ap, credential: config.token) }
        defer { waiting.cancel(); a.disconnectRelay(); b.disconnectRelay() }
        try await wait("first endpoint waiting in relay room") { a.relayStatus.contains("等待另一端上线") }
        a.disconnectRelay()
        async let newA: Void = a.establishRelay(ap, credential: config.token)
        async let newB: Void = b.establishRelay(bp, credential: config.token)
        _ = try await (newA, newB)
        do { try await waiting.value; XCTFail("Cancelled old attempt unexpectedly succeeded") } catch is CancellationError { } catch { XCTFail("Stale attempt was not isolated: \(error)") }
        try await wait("replacement relay connects") { a.devices.connected.contains(b.devices.localID) && b.devices.connected.contains(a.devices.localID) }
        XCTAssertTrue(a.relayStatus.contains("身份已验证"))
        XCTAssertTrue(a.devices.relayPeers.contains(b.devices.localID))
        print("RELAY_ACCEPTANCE waiting_cancel_immediate_replacement=passed")
    }

    func testAutomaticRelayRecoveryPartialTransferAndDuplicateRequests() async throws {
        let (a,b,root) = try await livePeers(), config = try relayConfiguration()
        let aid = a.devices.localID, bid = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        a.devices.disconnect(bid)
        try await wait("initial direct closed") { b.devices.connected.isEmpty }
        for (local,remote) in [(a,b),(b,a)] {
            local.editProfile(remote.devices.localID) { $0.relayURL = config.url; $0.relayFingerprint = config.fingerprint }
            local.store.update { $0.devices?[0].address = LANAddress(host: "127.0.0.1", port: 1) }
            let delay = local === a ? 0.3 : 0.5
            local.retryDelay = { _ in delay }
            local.enableRelay(remote.devices.localID, credential: config.token)
        }
        try await wait("automatic relay connected", timeout: 30) { a.devices.connected.contains(bid) && b.devices.connected.contains(aid) }
        let note = NoteDocument(title: "automatic recovery", text: String(repeating: "重试不会重复创建", count: 70000))
        a.store.update { $0.notes = [note] }; a.editProfile(bid) { $0.keys = ["note:" + note.id] }
        var interrupted = false, sawRetry = false
        var resumed: [SyncTransferProgress] = []
        let checkpoints = a.devices.$syncProgress.sink { updates in
            if let sent = updates[bid], sent.outgoing, sent.resumedAt > 0, sent.complete { resumed.append(sent) }
        }
        defer { checkpoints.cancel() }
        let status = a.$recovery.sink { if $0[bid]?.phase == .retrying { sawRetry = true } }
        let observer = a.$progress.sink { values in
            if !interrupted, let value = values[bid], value > 0 && value < 1 {
                interrupted = true; a.devices.disconnect(bid, error: LANError.transient("模拟传输期间网络中断"))
            }
        }
        defer { observer.cancel(); status.cancel() }
        for _ in 0..<10 { a.synchronize(bid) }
        try await wait("automatic resend completed", timeout: 60) {
            interrupted && a.profiles[0].lastExchange != nil && !a.profiles[0].waiting && !a.busy.contains(bid)
        }
        XCTAssertTrue(sawRetry); XCTAssertEqual(b.state.pending.count, 1)
        XCTAssertEqual(resumed.first?.resumedAt, 100_000)
        print("SYNC_RESUME partial=\(resumed.first?.resumedAt ?? -1)")
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        XCTAssertEqual(try a.makeBatch(for: bid), try a.makeBatch(for: bid), "Retries must reuse the batch identity")
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes, [note])
        let count = b.state.revisions.count
        a.synchronize(bid); b.synchronize(aid)
        try await wait("simultaneous exchanges converge", timeout: 40) { !a.profiles[0].waiting && !b.profiles[0].waiting && a.busy.isEmpty && b.busy.isEmpty }
        XCTAssertTrue(b.state.pending.isEmpty); XCTAssertEqual(b.state.revisions.count, count)
        XCTAssertTrue(a.store.flush()); XCTAssertTrue(b.store.flush())
        XCTAssertEqual(WorkspaceStore(directory: root.appendingPathComponent("b")).data.notes, [note])
        // Lose the final ACK only after the receiving database has durably committed the batch.
        let received = b.state.history.filter { $0.result == "已接收待审核" }.count
        let previousExchange = a.profiles[0].lastExchange
        resumed.removeAll()
        var lostAck = false
        b.devices.receiveSync = { [weak b] data, peer in
            guard let b else { throw LANError.cancelled }
            let result = try b.receive(data, from: peer)
            if !lostAck { lostAck = true; b.devices.disconnect(peer, error: LANError.transient("模拟持久接收后确认丢失")) }
            return result
        }
        a.store.update { $0.notes[0].text = "确认丢失后只保留一个待审核批次" }
        a.synchronize(bid)
        try await wait("lost ACK automatically reconciled", timeout: 40) {
            lostAck && a.profiles[0].lastExchange != previousExchange && !a.profiles[0].waiting && !a.busy.contains(bid)
        }
        XCTAssertEqual(b.state.pending.count, 1)
        XCTAssertEqual(b.state.history.filter { $0.result == "已接收待审核" }.count, received + 1)
        let saved = try XCTUnwrap(resumed.last)
        XCTAssertEqual(saved.resumedAt, saved.total)
        print("SYNC_RESUME lost_ack_skipped=\(saved.resumedAt)")
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes[0].text, "确认丢失后只保留一个待审核批次")
        print("AUTO_RECOVERY partial_transfer lost_final_ack retry duplicate_requests simultaneous_exchange persistence=passed")
    }

    func testRecoveryPauseCancelAndRestartIntent() async throws {
        let (a,b,root) = try await livePeers()
        let peer = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        a.devices.disconnect(peer)
        try await wait("direct closed") { b.devices.connected.isEmpty }
        a.editProfile(peer) { $0.relayURL = "tcp://127.0.0.1:1" }
        a.retryDelay = { _ in 0.2 }
        let token = String(repeating: "test-secret-", count: 4)
        a.enableRelay(peer, credential: token); a.synchronize(peer)
        try await wait("failed network schedules retry") { a.recovery[peer]?.phase == .retrying }
        a.pause(peer, true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertEqual(a.recovery[peer]?.phase, .stopped)
        XCTAssertTrue(a.devices.connected.isEmpty)
        a.pause(peer, false)
        try await wait("resume retries") { a.recovery[peer]?.phase == .retrying }
        a.setAutomaticRecovery(peer, enabled: false)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(a.recovery[peer]?.phase, .blocked)
        a.setAutomaticRecovery(peer, enabled: true)
        try await wait("retry enabled") { a.recovery[peer]?.phase == .retrying }
        a.shutdown()
        let reopened = WorkspaceStore(directory: root.appendingPathComponent("a"))
        XCTAssertTrue(reopened.data.syncState?.profiles[0].waiting == true)
        XCTAssertTrue(reopened.data.syncState?.profiles[0].relayEnabled == true)
        let restored = SyncController(store: reopened, devices: a.devices)
        restored.credentialLookup = { _ in token }; restored.retryDelay = { _ in 0.2 }
        defer { restored.shutdown() }
        try await wait("restart restores intent") { restored.recovery[peer]?.phase == .retrying }
        restored.cancel(peer)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(restored.recovery[peer]?.phase, .stopped)
        XCTAssertFalse(restored.profiles[0].waiting); XCTAssertEqual(restored.profiles[0].relayEnabled, false)
        let saved = WorkspaceStore(directory: root.appendingPathComponent("a"))
        XCTAssertEqual(saved.data.syncState?.profiles[0].relayEnabled, false)
        XCTAssertFalse(String(decoding: try SyncCodec.encode(saved.data), as: UTF8.self).contains(token))
        print("AUTO_RECOVERY pause resume disable_retry restart cancel no_secret_persistence=passed")
    }

    func testRelayAuthenticationFailureBlocksAutomaticRetry() async throws {
        let (a,b,_) = try await livePeers(), config = try relayConfiguration()
        let peer = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        a.devices.disconnect(peer)
        try await wait("direct closed") { b.devices.connected.isEmpty }
        a.editProfile(peer) { $0.relayURL = config.url; $0.relayFingerprint = config.fingerprint }
        a.retryDelay = { _ in 0.05 }
        a.enableRelay(peer, credential: String(repeating: "wrong-token-", count: 4))
        try await wait("authentication blocks retry", timeout: 20) { a.recovery[peer]?.phase == .blocked }
        let attempt = a.recovery[peer]?.attempt
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(a.recovery[peer]?.attempt, attempt); XCTAssertNil(a.recovery[peer]?.nextAttempt)
        XCTAssertTrue(a.devices.connected.isEmpty)
        XCTAssertTrue(a.recovery[peer]?.detail.contains("令牌") == true)
        print("AUTO_RECOVERY invalid_token_requires_manual_fix=passed")
    }

    func testNetworkDisableUnpairAndScopeFailureDoNotLoop() async throws {
        let (a,b,_) = try await livePeers(), peer = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        let note = NoteDocument(title: "range", text: "must not auto apply")
        a.store.update { $0.notes = [note] }; a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        b.editProfile(a.devices.localID) { $0.receiveKinds = [] }
        a.retryDelay = { _ in 0.1 }; a.synchronize(peer)
        try await wait("scope rejection blocks retry") { a.recovery[peer]?.phase == .blocked }
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertTrue(b.state.pending.isEmpty)
        let historyCount = a.state.history.count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(a.state.history.count, historyCount)
        a.editProfile(peer) { $0.relayURL = "tcp://127.0.0.1:1" }
        a.enableRelay(peer, credential: String(repeating: "test-secret-", count: 4))
        try await wait("retry before network stop") { a.recovery[peer]?.phase == .retrying }
        a.devices.stop()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(a.devices.connected.isEmpty); XCTAssertTrue(a.busy.isEmpty)
        XCTAssertEqual(a.status(peer), "网络服务未开启")
        try await a.devices.start(port: 0, advertise: false)
        try await wait("network restart resumes recovery") { a.recovery[peer]?.phase == .retrying }
        a.devices.unpair(peer)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(a.profiles[0].relayEnabled, false); XCTAssertFalse(a.profiles[0].waiting)
        XCTAssertEqual(a.status(peer), "设备信任已撤销")
        XCTAssertTrue(a.devices.connected.isEmpty)
    }
    func testBackoffBoundsAndOlderProfilesDecode() throws {
        XCTAssertEqual((1...8).map(SyncRecovery.delay), [2,4,8,16,32,60,60,60])
        let old = SyncProfile(id: "old")
        let decoded = try JSONDecoder().decode(SyncProfile.self, from: SyncCodec.encode(old))
        XCTAssertNil(decoded.relayEnabled); XCTAssertNil(decoded.automaticRecovery)
        XCTAssertFalse(SyncRecovery.canRetry(LANError.message("invalid data")))
        XCTAssertFalse(SyncRecovery.canRetry(LANError.cancelled))
        XCTAssertTrue(SyncRecovery.canRetry(LANError.transient("offline")))
    }

    func testPublicRelayInvalidCertificateDoesNotRetry() async throws {
        guard ProcessInfo.processInfo.environment["HAPPY_SYNC_TEST_RELAY"]?.hasPrefix("tls://") == true else { throw XCTSkip("Requires the configured public TLS relay") }
        let (a,b,_) = try await livePeers(), config = try relayConfiguration(), peer = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        a.devices.disconnect(peer)
        try await wait("direct closed") { b.devices.connected.isEmpty }
        a.editProfile(peer) { $0.relayURL = config.url; $0.relayFingerprint = String(repeating: "0", count: 64) }
        a.retryDelay = { _ in 0.05 }; a.enableRelay(peer, credential: config.token)
        try await wait("incorrect certificate blocks retry", timeout: 20) { a.recovery[peer]?.phase == .blocked }
        let attempt = a.recovery[peer]?.attempt
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(a.recovery[peer]?.attempt, attempt); XCTAssertTrue(a.devices.connected.isEmpty)
        XCTAssertTrue(a.recovery[peer]?.detail.contains("证书") == true)
        print("AUTO_RECOVERY invalid_certificate_requires_manual_fix=passed")
    }


    private func isolatedPair(_ config: (url: String, token: String, fingerprint: String)) async throws -> (SyncController, SyncController) {
        let (a,b,_) = try await livePeers()
        a.devices.endPairing(); b.devices.endPairing()
        a.devices.disconnect(b.devices.localID)
        try await wait("direct connection closed") { a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        for (local, remote) in [(a,b),(b,a)] {
            local.editProfile(remote.devices.localID) { $0.relayURL = config.url; $0.relayFingerprint = config.fingerprint }
            local.store.update { $0.devices?[0].address = LANAddress(host: "127.0.0.1", port: 1) }
        }
        return (a,b)
    }

    func testRecoveryAfterRealRelayRoomExpiry() async throws {
        guard ProcessInfo.processInfo.environment["HAPPY_SYNC_LONG_OFFLINE"] == "1" else { throw XCTSkip("Opt in to the real 120-second relay wait") }
        let config = try relayConfiguration(), (a,b) = try await isolatedPair(config)
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        let note = NoteDocument(title: "跨会话恢复", text: "first")
        a.store.update { $0.notes = [note] }
        a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        a.enableRelay(peer, credential: config.token)
        a.synchronize(peer)
        try await wait("waiting for offline device") { a.status(peer).contains("等待另一端") }
        let start = ContinuousClock.now
        try await wait("a fresh room after the first room expired", timeout: 165) {
            (a.recovery[peer]?.attempt ?? 0) > 0 && a.status(peer).contains("等待另一端")
        }
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(119))
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertNil(a.profiles[0].lastExchange)
        a.store.update { $0.notes[0].text = "latest" }
        b.enableRelay(a.devices.localID, credential: config.token)
        try await wait("long offline queue automatically drains", timeout: 30) { !a.profiles[0].waiting && b.state.pending.count == 1 }
        try b.review(b.state.pending[0])
        XCTAssertEqual(b.store.data.notes[0].text, "latest")
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        print("RESILIENCE expired_room elapsed=\(elapsed) latest_revision_once=passed")
    }

    private func launchRelay(port: UInt16 = 0, token: String, slow: Bool = false) throws -> (Process, UInt16) {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("relay")
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = slow
            ? ["python3", directory.appendingPathComponent("slow_test_relay.py").path, String(port)]
            : ["python3", directory.appendingPathComponent("server.py").path, "--local-test", "--host", "127.0.0.1", "--port", String(port)]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin", "HAPPY_RELAY_TOKEN": token]
        process.standardOutput = pipe
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        let text = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let number = text.components(separatedBy: "port ").last?.split(separator: ";").first
        let actual = try XCTUnwrap(number.flatMap { UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        return (process, actual)
    }

    private func relayFilePeers() async throws -> (SyncController, SyncController, URL) {
        let token = UUID().uuidString
        let (_, port) = try launchRelay(token: token)
        let (a,b) = try await isolatedPair(("tcp://127.0.0.1:\(port)", token, ""))
        for (local,remote) in [(a,b),(b,a)] {
            local.retryDelay = { _ in 0.45 }
            local.enableRelay(remote.devices.localID, credential: token)
        }
        try await wait("paired relay") { a.devices.connected.contains(b.devices.localID) && b.devices.connected.contains(a.devices.localID) }
        return (a, b, a.devices.dataDirectory.deletingLastPathComponent())
    }

    func testRelayFileRenewsTwiceWithOneConsentAndOneReceipt() async throws {
        let (a, b, root) = try await relayFilePeers()
        defer { a.shutdown(); b.shutdown() }
        let file = root.appendingPathComponent("sessions.bin")
        let data = Data((0..<259).map { UInt8($0 % 251) }) + Data(repeating: 29, count: 3 * 1024 * 1024)
        try data.write(to: file)
        let peer = b.devices.localID
        var turns = 0
        a.devices.relayRenewalDue = { _ in
            if turns >= 2 { return false }
            turns += 1
            return true
        }
        var prompts = 0
        let sub = b.devices.$receiveRequests.sink { if !$0.isEmpty { prompts += 1 } }
        defer { sub.cancel() }
        XCTAssertTrue(a.devices.sendFiles([try FileReference(url: file)], to: peer))
        try await wait("initial consent") { b.devices.receiveRequests.count == 1 }
        let offer = b.devices.receiveRequests[0]
        await b.devices.respondToReceive(offer, destination: root)
        try await wait("automatic session continuation") { a.devices.jobs[offer.id]?.state == .completed }
        XCTAssertEqual(turns, 2)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(a.devices.jobs[offer.id]?.resumedAt, Int64(2 * LANFileRules.chunkSize))
        XCTAssertEqual(b.devices.history.map(\.id), [offer.id])
        XCTAssertEqual(a.devices.history.map(\.id), [offer.id])
        let paths = try XCTUnwrap(b.devices.jobs[offer.id]?.receivedPaths)
        XCTAssertEqual(paths.count, 1)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[0])), data)
        XCTAssertTrue(a.devices.relayContinuations.isEmpty)
        XCTAssertTrue(b.devices.relayContinuations.isEmpty)
        XCTAssertLessThanOrEqual(a.recovery[peer]?.attempt ?? 0, 1)
    }

    func testRelayFilePauseAndCancelWhileReconnecting() async throws {
        for pause in [true, false] {
            let (a, b, root) = try await relayFilePeers()
            defer { a.shutdown(); b.shutdown() }
            let peer = b.devices.localID
            let file = root.appendingPathComponent("stop.bin")
            try Data(repeating: 11, count: 2 * 1024 * 1024).write(to: file)
            a.devices.relayRenewalDue = { _ in true }
            XCTAssertTrue(a.devices.sendFiles([try FileReference(url: file)], to: peer))
            try await wait("initial consent") { !b.devices.receiveRequests.isEmpty }
            let offer = b.devices.receiveRequests[0], id = offer.id
            await b.devices.respondToReceive(offer, destination: root)
            try await wait("both queued for renewal") {
                a.devices.relayContinuations[peer] == id && b.devices.relayContinuations[a.devices.localID] == id
            }
            let partial = try XCTUnwrap(b.devices.jobs[id]?.partial)
            let before = try XCTUnwrap(b.devices.jobs[id]?.completedBytes)
            if pause { b.devices.pauseTransfer(id) } else { a.devices.cancelTransfer(id) }
            try await wait("connection returns without restarting stopped file") {
                a.devices.connected.contains(peer) && b.devices.connected.contains(a.devices.localID)
            }
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(b.devices.jobs[id]?.state, pause ? .paused : .cancelled)
            XCTAssertEqual(b.devices.jobs[id]?.completedBytes, before)
            XCTAssertEqual(FileManager.default.fileExists(atPath: partial.path), pause)
            XCTAssertTrue(a.devices.relayContinuations.isEmpty && b.devices.relayContinuations.isEmpty)
            XCTAssertTrue(b.devices.receiveRequests.isEmpty)
            XCTAssertFalse(a.devices.hasActiveTransfers || b.devices.hasActiveTransfers)
            if pause {
                a.devices.relayRenewalDue = { _ in false }
                a.devices.retry(try XCTUnwrap(a.devices.jobs[id]))
                try await wait("manual continuation asks again") { !b.devices.receiveRequests.isEmpty }
                await b.devices.respondToReceive(b.devices.receiveRequests[0], destination: root)
                try await wait("manual continuation completed") { a.devices.jobs[id]?.state == .completed }
                XCTAssertEqual(a.devices.jobs[id]?.resumedAt, before)
            }
        }
    }

    func testRelayFileLostCompletionUsesReceiptWithoutAnotherOffer() async throws {
        let (a,b,root) = try await relayFilePeers()
        defer { a.shutdown(); b.shutdown() }
        let url = root.appendingPathComponent("receipt.bin")
        let payload = Data(repeating: 93, count: LANFileRules.chunkSize + 23)
        try payload.write(to: url)
        XCTAssertTrue(a.devices.sendFiles([try FileReference(url: url)], to: b.devices.localID))
        try await wait("first offer") { !b.devices.receiveRequests.isEmpty }
        let request = b.devices.receiveRequests[0]
        var disconnected = false
        let observer = b.devices.$jobs.sink { jobs in
            if !disconnected, jobs[request.id]?.state == .completed {
                disconnected = true
                b.devices.disconnect(a.devices.localID, error: LANError.transient("lost completion"))
            }
        }
        defer { observer.cancel() }
        await b.devices.respondToReceive(request, destination: root)
        try await wait("sender receives duplicate-safe receipt") { a.devices.jobs[request.id]?.state == .completed }
        XCTAssertTrue(disconnected)
        XCTAssertEqual(a.devices.jobs[request.id]?.resumedAt, Int64(payload.count))
        XCTAssertEqual(b.devices.history.map(\.id), [request.id])
        XCTAssertTrue(b.devices.receiveRequests.isEmpty)
        let path = try XCTUnwrap(b.devices.history.first?.receivedPaths.first)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), payload)
    }

    func testDisablingAutomaticRecoveryRevokesRelayFileContinuation() async throws {
        let (a,b,root) = try await relayFilePeers()
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        let url = root.appendingPathComponent("manual.bin")
        try Data(repeating: 22, count: 1048576).write(to: url)
        a.devices.relayRenewalDue = { _ in true }
        XCTAssertTrue(a.devices.sendFiles([try FileReference(url: url)], to: peer))
        try await wait("first offer") { !b.devices.receiveRequests.isEmpty }
        let request = b.devices.receiveRequests[0]
        await b.devices.respondToReceive(request, destination: root)
        try await wait("renewal scheduled") { a.devices.relayContinuations[peer] == request.id }
        a.setAutomaticRecovery(peer, enabled: false)
        a.retryNow(peer)
        try await wait("manual connection") { a.devices.connected.contains(peer) && b.devices.connected.contains(a.devices.localID) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(a.devices.relayContinuations.isEmpty && b.devices.relayContinuations.isEmpty)
        XCTAssertEqual(b.devices.jobs[request.id]?.completedBytes, Int64(LANFileRules.chunkSize))
        XCTAssertTrue(b.devices.receiveRequests.isEmpty)
        XCTAssertEqual(a.devices.jobs[request.id]?.state, .failed)
    }

    func testServerProcessRestartWithQueuedExchange() async throws {
        let token = UUID().uuidString
        let (first, port) = try launchRelay(token: token)
        let (a,b) = try await isolatedPair(("tcp://127.0.0.1:\(port)", token, ""))
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        for (local,remote) in [(a,b),(b,a)] {
            local.retryDelay = { _ in 0.35 }
            local.enableRelay(remote.devices.localID, credential: token)
        }
        try await wait("first server authenticated") { a.devices.connected.contains(peer) && b.devices.connected.contains(a.devices.localID) }
        let note = NoteDocument(title: "重启测试", text: "save once")
        a.store.update { $0.notes = [note] }
        a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        first.terminate()
        try await wait("both clients detect process loss") { !first.isRunning && a.devices.connected.isEmpty && b.devices.connected.isEmpty }
        a.synchronize(peer)
        try await wait("at least two failed reconnects") { (a.recovery[peer]?.attempt ?? 0) >= 2 }
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertTrue(b.state.pending.isEmpty)
        let (second, actual) = try launchRelay(port: port, token: token)
        XCTAssertEqual(actual, port); XCTAssertNotEqual(first.processIdentifier, second.processIdentifier)
        try await wait("restarted relay recovers without manual connect") { !a.profiles[0].waiting && b.state.pending.count == 1 }
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes, [note])
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        print("RESILIENCE server_restart old_pid=\(first.processIdentifier) new_pid=\(second.processIdentifier) queued_once=passed")
    }

    func testWeakNetworkSilentStallAndJitter() async throws {
        let token = UUID().uuidString
        let (_, port) = try launchRelay(token: token, slow: true)
        let (a,b) = try await isolatedPair(("tcp://127.0.0.1:\(port)", token, ""))
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        a.enableRelay(peer, credential: token); b.enableRelay(a.devices.localID, credential: token)
        let note = NoteDocument(title: "弱网", text: String(repeating: "test", count: 60000))
        a.store.update { $0.notes = [note] }
        a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        a.synchronize(peer)
        try await wait("first chunk delivered under latency") { (a.progress[peer] ?? 0) > 0 }
        try await wait("silent link timed out", timeout: 42) { a.state.history.contains { $0.result == "失败" && $0.detail.contains("超时") } }
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertNil(a.profiles[0].lastExchange); XCTAssertTrue(b.state.pending.isEmpty)
        try await wait("fresh exchange after stall", timeout: 35) { !a.profiles[0].waiting && b.state.pending.count == 1 }
        XCTAssertGreaterThan(a.devices.syncProgress[peer]?.resumedAt ?? 0, 0)
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes, [note])
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        print("RESILIENCE weak_network jitter=10-40ms_per_8KiB silent_stall=34s timeout_recovered_once=passed")
    }

    func testSleepWakeNetworkFlapsAndManualStops() async throws {
        let config = try relayConfiguration(), (a,b) = try await isolatedPair(config)
        let aid = a.devices.localID, bid = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        let center = NotificationCenter()
        a.monitorSystemEvents(center: center)
        a.retryDelay = { _ in 0.35 }; b.retryDelay = { _ in 0.4 }
        a.enableRelay(bid, credential: config.token); b.enableRelay(aid, credential: config.token)
        try await wait("both endpoints ready", timeout: 25) { a.devices.connected.contains(bid) && b.devices.connected.contains(aid) }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await wait("sleep released old relay") { a.availability == .sleeping && a.devices.connected.isEmpty }
        let note = NoteDocument(title: "pending on wake", text: "queued while suspended")
        a.store.update { $0.notes = [note] }
        a.editProfile(bid) { $0.keys = ["note:" + note.id] }
        a.synchronize(bid)
        a.networkChanged(available: true)
        XCTAssertTrue(a.status(bid).contains("休眠")); XCTAssertTrue(a.profiles[0].waiting)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await wait("wake observed") { a.availability == .waking || a.availability == .offline }
        a.networkChanged(available: false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(a.status(bid).contains("网络离线")); XCTAssertTrue(a.devices.relayPeers.isEmpty)
        XCTAssertTrue(b.state.pending.isEmpty)
        for _ in 0..<6 { a.networkChanged(available: true); a.networkChanged(available: false) }
        a.networkChanged(available: true)
        XCTAssertTrue(a.status(bid).contains("等待网络稳定"))
        try await wait("wake reconnect drains once", timeout: 30) { !a.profiles[0].waiting && b.state.pending.count == 1 }
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes, [note])
        let completed = a.profiles[0].lastExchange
        a.networkChanged(available: true)
        try await wait("online to online route switch reconnects", timeout: 25) {
            a.availability == .ready && a.devices.connected.contains(bid) && b.devices.connected.contains(aid)
        }
        XCTAssertEqual(a.profiles[0].lastExchange, completed)
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        a.systemWillSleep(); a.synchronize(bid); a.systemDidWake()
        a.pause(bid, true)
        a.networkChanged(available: false); a.networkChanged(available: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(a.status(bid), "同步已暂停")
        XCTAssertTrue(a.devices.relayPeers.isEmpty); XCTAssertTrue(a.profiles[0].waiting)
        a.pause(bid, false)
        a.networkChanged(available: true)
        a.cancel(bid)
        a.systemWillSleep(); a.systemDidWake(); a.networkChanged(available: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(a.status(bid).contains("已取消"))
        XCTAssertTrue(a.devices.relayPeers.isEmpty); XCTAssertTrue(a.busy.isEmpty)
        XCTAssertFalse(a.profiles[0].waiting); XCTAssertEqual(a.profiles[0].relayEnabled, false)
        XCTAssertEqual(a.profiles[0].lastExchange, completed)
        print("RESILIENCE sleep_notification wake_notification path_flapping online_switch pause_and_cancel=passed")
    }

    func testDisabledRecoveryAndCancelledScheduledConnection() async throws {
        let config = try relayConfiguration(), (a,b) = try await isolatedPair(config)
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        var attempts = 0
        let observer = a.$relayStatus.sink { if $0.contains("正在连接中转服务器") { attempts += 1 } }
        defer { observer.cancel() }
        a.enableRelay(peer, credential: config.token)
        a.cancel(peer)
        a.systemWillSleep(); a.systemDidWake(); a.networkChanged(available: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(attempts, 0); XCTAssertTrue(a.devices.relayPeers.isEmpty)
        a.setAutomaticRecovery(peer, enabled: false)
        a.enableRelay(peer, credential: config.token)
        try await wait("one manual attempt allowed") { a.status(peer).contains("等待另一端") }
        a.networkChanged(available: false)
        a.networkChanged(available: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(attempts, 1); XCTAssertEqual(a.recovery[peer]?.phase, .blocked)
        XCTAssertTrue(a.devices.relayPeers.isEmpty)
        a.retryNow(peer)
        try await wait("manual retry allowed after switch") { attempts == 2 }
        a.pause(peer, true)
        a.networkChanged(available: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(attempts, 2); XCTAssertTrue(a.devices.relayPeers.isEmpty)
    }

    func testSwitchRoutesDuringSendAndPauseBeforeReconnect() async throws {
        let config = try relayConfiguration(), (a,b) = try await isolatedPair(config)
        defer { a.shutdown(); b.shutdown() }
        let peer = b.devices.localID
        a.enableRelay(peer, credential: config.token)
        b.enableRelay(a.devices.localID, credential: config.token)
        let note = NoteDocument(title: "切网中断", text: String(repeating: "switch", count: 60000))
        a.store.update { $0.notes = [note] }; a.editProfile(peer) { $0.keys = ["note:" + note.id] }
        var switched = false
        let observer = a.$progress.sink { values in
            guard !switched, let progress = values[peer], progress > 0 && progress < 1 else { return }
            switched = true
            Task { @MainActor in a.networkChanged(available: false) }
        }
        defer { observer.cancel() }
        a.synchronize(peer)
        try await wait("mid-transfer switch cleans up old receiver", timeout: 30) {
            switched && a.availability == .offline && !b.devices.hasActiveSync && b.devices.connected.isEmpty
        }
        XCTAssertTrue(a.profiles[0].waiting); XCTAssertNil(a.profiles[0].lastExchange)
        XCTAssertTrue(b.state.pending.isEmpty)
        a.networkChanged(available: true)
        try await Task.sleep(for: .milliseconds(650))
        a.pause(peer, true)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(a.devices.relayPeers.isEmpty); XCTAssertTrue(a.profiles[0].waiting)
        XCTAssertEqual(a.status(peer), "同步已暂停")
        a.pause(peer, false)
        try await wait("resume once after manual pause", timeout: 35) { !a.profiles[0].waiting && b.state.pending.count == 1 }
        XCTAssertGreaterThan(a.devices.syncProgress[peer]?.resumedAt ?? 0, 0)
        try b.review(b.state.pending[0])
        XCTAssertEqual(b.store.data.notes, [note])
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        print("RESILIENCE mid_transfer_switch pause_during_debounce resume_once=passed")
    }

    func testDirectQueueAfterWakeAndNetworkServiceRestart() async throws {
        let (a,b,_) = try await livePeers(), peer = b.devices.localID
        defer { a.shutdown(); b.shutdown() }
        a.systemWillSleep()
        a.devices.disconnect(peer)
        try await wait("initial direct close") { b.devices.connected.isEmpty }
        a.store.update { $0.devices?[0].address = LANAddress(host: "127.0.0.1", port: b.devices.listenPort) }
        a.synchronize(peer)
        a.systemDidWake()
        a.devices.stop()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(a.devices.connected.isEmpty); XCTAssertTrue(a.profiles[0].waiting)
        try await a.devices.start(port: 0, advertise: false)
        try await wait("queued direct exchange after restart") { a.profiles[0].lastExchange != nil && !a.profiles[0].waiting }
        XCTAssertTrue(a.devices.relayPeers.isEmpty)
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
    }

    func testColdStartWithOldWorkspaceHonorsPersistedStops() async throws {
        let config = try relayConfiguration(), root = try directory()
        let left = try await LANIdentityMaterial.generate(), right = try await LANIdentityMaterial.generate()
        let last = Date().addingTimeInterval(-45 * 86400)
        let note = NoteDocument(title: "久未上线", text: "待审核正文")
        let peer = right.fingerprint
        let old = WorkspaceStore(directory: root.appendingPathComponent("a"))
        let paused = String(repeating: "a", count: 64), cancelled = String(repeating: "b", count: 64)
        let disabled = String(repeating: "c", count: 64)
        func profile(_ id: String) -> SyncProfile {
            var p = SyncProfile(id: id)
            p.paused = false; p.receiveKinds = ["note"]; p.relayEnabled = true
            p.relayURL = config.url; p.relayFingerprint = config.fingerprint
            p.lastExchange = last
            return p
        }
        let offline = LANAddress(host: "127.0.0.1", port: 1)
        old.update { data in
            data.devices = [peer, paused, cancelled, disabled].map { LANDevice(id: $0, name: String($0.prefix(8)), address: offline) }
            data.syncState = SyncState()
            data.syncState?.profiles = data.devices!.map { device in
                var p = profile(device.id)
                p.keys = ["note:" + note.id]; p.waiting = device.id != cancelled
                if device.id == cancelled { p.relayEnabled = false }
                if device.id == paused { p.paused = true }
                if device.id == disabled { p.automaticRecovery = false }
                return p
            }
            data.notes = [note]
        }
        XCTAssertTrue(old.flush())
        let fresh = WorkspaceStore(directory: root.appendingPathComponent("a"))
        let other = WorkspaceStore(directory: root.appendingPathComponent("b"))
        other.update { data in
            data.devices = [LANDevice(id: left.fingerprint, name: "left", address: offline)]
            data.syncState = SyncState(); data.syncState?.profiles = [profile(left.fingerprint)]
        }
        let a = SyncController(store: fresh, devices: DeviceController(store: fresh, directory: root.appendingPathComponent("a"), identity: left))
        let b = SyncController(store: other, devices: DeviceController(store: other, directory: root.appendingPathComponent("b"), identity: right))
        defer { a.shutdown(); b.shutdown(); a.devices.stop(); b.devices.stop() }
        var lookups = 0
        a.credentialLookup = { _ in lookups += 1; return config.token }
        b.credentialLookup = { _ in config.token }
        a.networkChanged(available: false)
        try await a.devices.start(port: 0, advertise: false)
        try await b.devices.start(port: 0, advertise: false)
        XCTAssertEqual(lookups, 0)
        a.systemWillSleep(); a.systemDidWake(); a.networkChanged(available: true)
        try await wait("reopened old queue", timeout: 30) { a.profiles[0].lastExchange != last && b.state.pending.count == 1 }
        XCTAssertEqual(lookups, 1); XCTAssertEqual(a.devices.relayPeers, [peer])
        XCTAssertEqual(a.status(paused), "同步已暂停")
        XCTAssertFalse(a.canCancel(cancelled)); XCTAssertEqual(a.recovery[disabled]?.phase, .blocked)
        XCTAssertEqual(a.state.history.filter { $0.result == "已交换待审核" }.count, 1)
        try b.review(b.state.pending[0]); XCTAssertEqual(b.store.data.notes, [note])
        print("RESILIENCE cold_start last_exchange_age_days=45 active_only=passed")
    }
}
