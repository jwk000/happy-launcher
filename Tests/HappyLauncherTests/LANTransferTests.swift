import XCTest
import CryptoKit
@testable import HappyLauncher

@MainActor
final class LANTransferTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncher-LAN-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func waitUntil(_ message: String, timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        guard condition() else { XCTFail(message); throw LANError.message(message) }
    }
    private func peers(advertise: Bool = false) async throws -> (DeviceController, DeviceController, URL) {
        let root = try directory()
        let left = DeviceController(store: WorkspaceStore(directory: root.appendingPathComponent("a")), directory: root.appendingPathComponent("a"), identity: try await LANIdentityMaterial.generate())
        let right = DeviceController(store: WorkspaceStore(directory: root.appendingPathComponent("b")), directory: root.appendingPathComponent("b"), identity: try await LANIdentityMaterial.generate())
        try await left.start(port: 0, advertise: advertise); try await right.start(port: 0, advertise: advertise)
        addTeardownBlock { await MainActor.run { left.stop(); right.stop() } }
        return (left, right, root)
    }
    private func pair(_ left: DeviceController, _ right: DeviceController) async throws {
        right.beginPairing()
        left.connect(LANAddress(host: "127.0.0.1", port: right.listenPort), expectedID: right.localID, pairing: true)
        try await waitUntil("Pairing failed: \(left.notice) / \(right.notice)") { !left.pairRequests.isEmpty && !right.pairRequests.isEmpty }
        XCTAssertEqual(left.pairRequests.first?.code, right.pairRequests.first?.code)
        XCTAssertEqual(left.pairRequests.first?.code.count, 14)
        left.confirmPair(left.pairRequests[0], accept: true); right.confirmPair(right.pairRequests[0], accept: true)
        try await waitUntil("Both peers must authenticate") { left.connected.contains(right.localID) && right.connected.contains(left.localID) }
    }
    func testHandoffRequiresBothApprovalsAndReturnsVerifiedContents() async throws {
        let root = try directory()
        let a = LauncherModel(directory:root.appendingPathComponent("sender"),identity:try await LANIdentityMaterial.generate())
        let b = LauncherModel(directory:root.appendingPathComponent("receiver"),identity:try await LANIdentityMaterial.generate())
        let left = a.devices, right = b.devices
        defer { left.stop(); right.stop() }
        try await left.start(port:0,advertise:false)
        try await right.start(port:0,advertise:false)
        try await pair(left,right)
        let file = root.appendingPathComponent("sample.dat")
        let data = Data([0,12,27,45,99,255])
        try data.write(to:file)
        let sample = try ToolImage.finish(ToolImage.bitmap(30,22),name:"shot")
        let text = "跨设备验收 · 12月"
        let input = try [HandoffItem(.text(text),"便签"),HandoffItem(.image(sample),"截图")] + HandoffItem.files([file],source:"Finder")
        let center = a.handoff
        try center.insert(input)
        center.route(.device)
        try await waitUntil("no draft") { center.draft != nil }
        center.prepare(try XCTUnwrap(center.draft),to:right.localID)
        try await waitUntil("no composer") { !center.busy }
        let folder = try XCTUnwrap(left.handoffFolder)
        XCTAssertTrue(left.jobs.isEmpty)
        XCTAssertTrue(right.receiveRequests.isEmpty)
        XCTAssertEqual(left.draftFiles.count,3)
        left.composerDeviceID = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath:folder.path))
        center.route(.device)
        try await waitUntil("no second draft") { center.draft != nil }
        center.prepare(try XCTUnwrap(center.draft),to:right.localID)
        try await waitUntil("not ready") { !center.busy }
        let outputFolder = try XCTUnwrap(left.handoffFolder)
        left.sendDraft()
        try await waitUntil("no consent request") { !right.receiveRequests.isEmpty }
        XCTAssertTrue(right.tasks[0].receivedPaths.isEmpty)
        await right.respondToReceive(right.receiveRequests[0],destination:root)
        try await waitUntil("transfer incomplete") { right.tasks.first?.state == .completed && left.tasks.first?.state == .completed }
        XCTAssertFalse(FileManager.default.fileExists(atPath:outputFolder.path))
        let urls = right.tasks[0].receivedPaths.map { URL(fileURLWithPath:$0) }
        XCTAssertEqual(urls.count,3)
        XCTAssertEqual(try TextTools.read(urls[0]),text)
        XCTAssertEqual(try ToolImage.load(urls[1]).width,30)
        XCTAssertEqual(try Data(contentsOf:urls[2]),data)
        XCTAssertEqual(try Data(contentsOf:file),data)
        b.handoff.addFiles(urls,source:"sender",reveal:false)
        XCTAssertEqual(b.handoff.items.count,3)
        b.handoff.selected = [b.handoff.items[0].id]
        b.handoff.run(.init(steps:[.init(op:.read),.init(op:.text,rule:.upper)],destination:.text))
        try await waitUntil("receiver flow incomplete") { !b.handoff.busy }
        XCTAssertEqual(b.textTools.input,text)
    }

    func testColdStartCompletesPublishedDirectoryWithoutReceipt() async throws {
        let root = try directory(), data = root.appendingPathComponent("workspace")
        let payload = Data(repeating: 45, count: LANFileRules.chunkSize)
        let files = [LANManifestFile(name: "data", size: Int64(payload.count), sha256: SyncCodec.hash(payload)),
                     LANManifestFile(name: "data", size: 0, sha256: SyncCodec.hash(Data()))]
        var record = LANTransferRecord(deviceID: "test", deviceName: "peer", outgoing: false,
                                       state: .verifying, files: files, totalBytes: Int64(payload.count), supportsResume: true)
        let sink = try LANIncomingBatch(files: files, parent: root, transferID: record.id)
        _ = try await sink.append(fileID: files[0].id, at: 0, data: payload)
        record.stagingPath = await sink.staging.path
        record.publication = try await sink.preparePublication()
        let store = WorkspaceStore(directory: data)
        store.update { $0.transferHistory = [record] }
        XCTAssertTrue(store.flush())
        let paths = try await sink.finish()
        // Simulate process death after rename, before committing the final database record.
        let controller = DeviceController(store: WorkspaceStore(directory: data), directory: data, identity: try await LANIdentityMaterial.generate())
        try await controller.start(port: 0, advertise: false)
        defer { controller.stop() }
        let saved = try XCTUnwrap(WorkspaceStore(directory: data).data.transferHistory)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.state, .completed)
        XCTAssertEqual(saved.first?.receivedPaths, paths)
        XCTAssertEqual(saved.first?.completedBytes, Int64(payload.count))
        XCTAssertNil(saved.first?.publication)
        XCTAssertNil(saved.first?.stagingPath)
        XCTAssertNil(controller.currentTransfer())
    }

    func testPublicationRecoveryDoesNotClaimChangedOrReplacedDirectory() async throws {
        let root = try directory()
        let data = Data([1, 2, 3])
        let file = LANManifestFile(name: "small", size: 3, sha256: SyncCodec.hash(data))
        let sink = try LANIncomingBatch(files: [file], parent: root, transferID: UUID().uuidString)
        let staging = await sink.staging, destination = await sink.destination
        _ = try await sink.append(fileID: file.id, at: 0, data: data)
        let marker = try await sink.preparePublication()
        XCTAssertNil(try marker.recover(staging: staging, manifest: [file]))
        _ = try await sink.finish()
        let path = destination.appendingPathComponent(file.name)
        try Data([1, 2, 4]).write(to: path)
        XCTAssertNil(try marker.recover(staging: staging, manifest: [file]))
        try FileManager.default.moveItem(at: destination, to: root.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try data.write(to: path)
        XCTAssertNil(try marker.recover(staging: staging, manifest: [file]))
        XCTAssertEqual(try Data(contentsOf: path), data)
    }

    func testResumeMultiFilePauseRestartAndLostCompletion() async throws {
        let (left, right, root) = try await peers()
        try await pair(left, right)
        let first = root.appendingPathComponent("start.bin"), second = root.appendingPathComponent("body.bin")
        let head = Data(repeating: 39, count: 150_003)
        let body = Data(repeating: 15, count: 5 * 1024 * 1024 + 123)
        try head.write(to: first); try body.write(to: second)
        let peer = right.localID
        var paused = false, dropped = false
        let observer = left.$jobs.sink { jobs in
            guard let job = jobs.values.first, job.completedBytes > head.count, !paused else { return }
            paused = true
            Task { @MainActor in left.pauseTransfer(job.id) }
        }
        defer { observer.cancel() }
        XCTAssertTrue(left.sendFiles(try [first, second].map { try FileReference(url: $0) }, to: peer))
        try await waitUntil("offer") { right.receiveRequests.count == 1 }
        let offer = right.receiveRequests[0], id = offer.id
        await right.respondToReceive(offer, destination: root)
        try await waitUntil("both paused") { left.jobs[id]?.state == .paused && right.jobs[id]?.state == .paused }
        let partial = try XCTUnwrap(right.jobs[id]?.partial)
        let saved = try Data(contentsOf: partial.appendingPathComponent("body.bin")).count + head.count
        XCTAssertGreaterThan(saved, head.count)
        XCTAssertLessThan(saved, head.count + body.count)
        let port = right.listenPort
        left.stop(); right.stop()
        left.jobs = [:]; right.jobs = [:]
        try await right.start(port: port, advertise: false)
        try await left.start(port: 0, advertise: false)
        XCTAssertTrue(left.connected.isEmpty)
        XCTAssertEqual(right.jobs[id]?.state, .paused)
        left.retry(try XCTUnwrap(left.jobs[id]))
        try await waitUntil("repeat consent") { right.receiveRequests.count == 1 }
        XCTAssertEqual(right.receiveRequests.first?.id, id)
        let ack = right.$jobs.sink { jobs in
            if jobs[id]?.state == .completed, !dropped {
                dropped = true
                right.disconnect(left.localID, error: LANError.transient("lost final ack"))
            }
        }
        defer { ack.cancel() }
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("completion ACK lost") { dropped && left.jobs[id]?.canResume == true }
        XCTAssertEqual(left.jobs[id]?.resumedAt, Int64(saved))
        XCTAssertEqual(right.jobs[id]?.resumedAt, Int64(saved))
        let paths = try XCTUnwrap(right.jobs[id]?.receivedPaths)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[0])), head)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[1])), body)
        left.retry(try XCTUnwrap(left.jobs[id]))
        try await waitUntil("receipt only") { left.jobs[id]?.state == .completed }
        XCTAssertEqual(left.jobs[id]?.resumedAt, Int64(head.count + body.count))
        XCTAssertEqual(right.history.map(\.id), [id])
        XCTAssertEqual(right.jobs[id]?.receivedPaths, paths)
        XCTAssertTrue(right.receiveRequests.isEmpty)
        print("FILE_RESUME saved=\(saved) lost_ack_skipped=\(head.count + body.count)")
    }

    func testInterruptedFileRefusesChangedSourceThenResumesAndCancels() async throws {
        let (left, right, root) = try await peers()
        try await pair(left, right)
        let peer = right.localID, file = root.appendingPathComponent("resume.dat")
        let payload = Data(repeating: 20, count: 8 * 1024 * 1024)
        try payload.write(to: file)
        XCTAssertTrue(left.sendFiles([try FileReference(url: file)], to: peer))
        try await waitUntil("offer") { !right.receiveRequests.isEmpty }
        let id = right.receiveRequests[0].id
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("progress") { (left.jobs[id]?.completedBytes ?? 0) > 0 }
        left.disconnect(peer, error: LANError.transient("lost network"))
        try await waitUntil("recoverable") { left.jobs[id]?.canResume == true && right.jobs[id]?.canResume == true }
        let partial = try XCTUnwrap(right.jobs[id]?.partial)
        try Data(repeating: 21, count: payload.count).write(to: file)
        left.retry(try XCTUnwrap(left.jobs[id]))
        try await waitUntil("source rejected") { left.jobs[id]?.detail.contains("已改变") == true }
        XCTAssertTrue(right.receiveRequests.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        try payload.write(to: file)
        left.retry(try XCTUnwrap(left.jobs[id]))
        try await waitUntil("offer after restoring source") { !right.receiveRequests.isEmpty }
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("resumed") { (left.jobs[id]?.resumedAt ?? 0) > 0 }
        right.cancelTransfer(id)
        try await waitUntil("cancelled") { left.jobs[id]?.state == .cancelled && right.jobs[id]?.state == .cancelled }
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: file), payload)
    }

    func testOfflineCancellationWinsOverPeerRetryOnReconnect() async throws {
        let (left,right,root) = try await peers()
        try await pair(left,right)
        let peer = right.localID, file = root.appendingPathComponent("cancel.dat")
        try Data(repeating: 1, count: 4 * 1024 * 1024).write(to: file)
        XCTAssertTrue(left.sendFiles([try FileReference(url: file)], to: peer))
        try await waitUntil("offer") { !right.receiveRequests.isEmpty }
        let id = right.receiveRequests[0].id
        var requested = false
        let observer = left.$jobs.sink { jobs in
            guard !requested, (jobs[id]?.completedBytes ?? 0) > 0 else { return }
            requested = true
            Task { @MainActor in right.pauseTransfer(id) }
        }
        defer { observer.cancel() }
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("paused") { left.jobs[id]?.state == .paused && right.jobs[id]?.state == .paused }
        let partial = try XCTUnwrap(right.jobs[id]?.partial)
        right.cancelTransfer(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        left.retry(try XCTUnwrap(left.jobs[id]))
        try await waitUntil("offline cancellation propagated") { left.jobs[id]?.state == .cancelled }
        XCTAssertTrue(right.receiveRequests.isEmpty)
        XCTAssertFalse(left.hasActiveTransfers)
    }

    func testResumeRejectsDamagedPrefixAndLinkedPartial() async throws {
        let root = try directory()
        let file = root.appendingPathComponent("source.bin")
        let original = Data(repeating: 2, count: 250_000)
        try original.write(to: file)
        let prepared = try LANPreparedBatch.prepare([file], under: root)
        defer { prepared.cleanup() }
        let id = UUID().uuidString
        let sink = try LANIncomingBatch(files: prepared.files, parent: root, transferID: id)
        _ = try await sink.append(fileID: prepared.files[0].id, at: 0, data: original.prefix(100_000))
        _ = await sink.cancel(keepPartial: true)
        let partial = await sink.staging.appendingPathComponent(file.lastPathComponent)
        try Data(repeating: 5, count: 100_000).write(to: partial)
        let resumed = try LANIncomingBatch(files: prepared.files, parent: root, transferID: id, resuming: true)
        let (size, proof) = try await resumed.restore()
        XCTAssertThrowsError(try prepared.verifyPrefix(index: 0, length: size, proof: proof))
        _ = await resumed.cancel(keepPartial: true)
        try FileManager.default.removeItem(at: partial)
        try FileManager.default.createSymbolicLink(at: partial, withDestinationURL: file)
        let linked = try LANIncomingBatch(files: prepared.files, parent: root, transferID: id, resuming: true)
        do { _ = try await linked.restore(); XCTFail("must reject a link") } catch {}
        _ = await linked.cancel()
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testTLSMutualPairingTransferHashAndReconnect() async throws {
        let (left, right, root) = try await peers()
        try await pair(left, right)
        let source = root.appendingPathComponent("sample-中文.bin"), payload = Data((0..<400_000).map { UInt8($0 % 251) })
        try payload.write(to: source)
        let empty = root.appendingPathComponent("empty.txt"); try Data().write(to: empty)
        XCTAssertTrue(left.sendFiles([try FileReference(url: source), try FileReference(url: empty)], to: right.localID))
        try await waitUntil("Receiver must request consent") { !right.receiveRequests.isEmpty }
        XCTAssertTrue(right.tasks[0].receivedPaths.isEmpty)
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("Transfer failed: \(left.notice) / \(right.notice)") { left.tasks.first?.state.terminal == true && right.tasks.first?.state.terminal == true }
        XCTAssertEqual(left.tasks.first?.state, .completed); XCTAssertEqual(right.tasks.first?.state, .completed)
        XCTAssertEqual(left.tasks.first?.completedBytes, Int64(payload.count))
        let paths = try XCTUnwrap(right.tasks.first?.receivedPaths)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[0])), payload)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[1])).count, 0)
        left.disconnect(right.localID)
        try await waitUntil("Disconnect") { left.connected.isEmpty && right.connected.isEmpty }
        left.pairingUntil = nil; right.pairingUntil = nil
        left.connectDevice(try XCTUnwrap(left.devices.first))
        try await waitUntil("Pinned reconnect") { left.connected.contains(right.localID) && right.connected.contains(left.localID) }
        XCTAssertTrue(left.pairRequests.isEmpty); XCTAssertTrue(right.pairRequests.isEmpty)
    }
    func testManifestAndSnapshotRejectUnsafePathsAndLinks() throws {
        let hash = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        for name in ["../file", "/tmp/file", "..", "a\\b", "a\nname"] {
            XCTAssertThrowsError(try LANFileRules.validate([LANManifestFile(name: name, size: 0, sha256: hash)]))
        }
        XCTAssertThrowsError(try LANFileRules.validate([LANManifestFile(name: "big", size: LANFileRules.maximumBytes + 1, sha256: hash)]))
        let root = try directory(), file = root.appendingPathComponent("file"), link = root.appendingPathComponent("link")
        try Data("safe".utf8).write(to: file); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try LANPreparedBatch.prepare([link], under: root.appendingPathComponent("cache")))
        XCTAssertThrowsError(try LANPreparedBatch.prepare([root], under: root.appendingPathComponent("cache")))
    }
    func testReceiveHashFailureCancellationAndCollisionProtection() async throws {
        let root = try directory(), content = Data("safe".utf8)
        let hash = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let file = LANManifestFile(name: "same.txt", size: 4, sha256: hash)
        let sink = try LANIncomingBatch(files: [file], parent: root, transferID: UUID().uuidString)
        do { _ = try await sink.append(fileID: file.id, at: 0, data: Data("evil".utf8)); XCTFail("Must fail hash") } catch {}
        _ = await sink.cancel()
        let staging = await sink.staging
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        do { _ = try await sink.finish(); XCTFail("Cancelled receiver cannot publish") } catch {}
        let second = LANManifestFile(name: "SAME.txt", size: 4, sha256: hash)
        let good = try LANIncomingBatch(files: [file, second], parent: root, transferID: UUID().uuidString)
        _ = try await good.append(fileID: file.id, at: 0, data: content)
        _ = try await good.append(fileID: second.id, at: 0, data: content)
        let paths = try await good.finish()
        XCTAssertNotEqual(paths[0].lowercased(), paths[1].lowercased())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths[0])), content)
        _ = await good.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths[0]))
    }
    func testBonjourDiscoveryUsesStableIdentityAndSeparatesTrust() async throws {
        let (left, right, _) = try await peers(advertise: true)
        try await waitUntil("Bonjour peers were not discovered", timeout: 12) {
            left.nearby.contains { $0.id == right.localID } && right.nearby.contains { $0.id == left.localID }
        }
        XCTAssertTrue(left.devices.isEmpty)
        XCTAssertTrue(left.connected.isEmpty)
        XCTAssertTrue(left.nearby.first { $0.id == right.localID }?.compatible == true)
        left.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(left.nearby.isEmpty)
    }
    func testUnknownAndWrongPinnedIdentityCannotConnect() async throws {
        let (left, right, _) = try await peers()
        left.connect(LANAddress(host: "127.0.0.1", port: right.listenPort), pairing: true)
        try await waitUntil("Closed pairing window must reject") { !left.connections.isEmpty }
        XCTAssertTrue(left.connected.isEmpty); XCTAssertTrue(right.pairRequests.isEmpty)
        right.beginPairing()
        let count = left.connections.count
        left.connect(LANAddress(host: "127.0.0.1", port: right.listenPort), expectedID: String(repeating: "a", count: 64), pairing: true)
        try await waitUntil("Wrong pinned certificate must fail", timeout: 15) { left.connections.count > count }
        XCTAssertTrue(left.devices.isEmpty); XCTAssertTrue(right.devices.isEmpty)
    }
    func testRejectThenRetryUsesCurrentSourceAndHistoryDoesNotUnpair() async throws {
        let (left, right, root) = try await peers()
        try await pair(left, right)
        let source = root.appendingPathComponent("retry.txt"); try Data("old".utf8).write(to: source)
        XCTAssertTrue(left.sendFiles([try FileReference(url: source)], to: right.localID))
        try await waitUntil("Offer") { !right.receiveRequests.isEmpty }
        await right.respondToReceive(right.receiveRequests[0], destination: nil)
        try await waitUntil("Rejected on both sides") { left.tasks.first?.state == .rejected && right.tasks.first?.state == .rejected }
        let previous = try XCTUnwrap(left.tasks.first)
        try Data("new content".utf8).write(to: source)
        left.retry(previous)
        XCTAssertEqual(left.composerDeviceID, right.localID)
        XCTAssertEqual(left.tasks.count, 1, "Retry only fills the draft until confirmed")
        left.sendDraft()
        try await waitUntil("Retry offer") { !right.receiveRequests.isEmpty }
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("Retry complete") { left.tasks.first?.state == .completed && right.tasks.first?.state == .completed }
        let path = try XCTUnwrap(right.tasks.first?.receivedPaths.first)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "new content")
        let workspace = left.store.activeWorkspace
        left.store.pin(kind: "device", sourceID: right.localID, workspaceID: workspace.id, group: workspace.groups[0], size: .medium)
        left.store.update { $0.connectionHistory = []; $0.transferHistory = [] }
        XCTAssertTrue(left.devices.first?.trusted == true)
        XCTAssertEqual(left.store.data.cards.last?.sourceID, right.localID)
        left.unpair(right.localID)
        XCTAssertFalse(left.devices.first!.trusted)
        XCTAssertEqual(left.status(left.devices[0]), "需重新配对")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        try await waitUntil("Both endpoints disconnect after unpair") { right.connected.isEmpty }
        try await pair(left, right)
        XCTAssertTrue(left.devices[0].trusted, "One-sided unpair can be repaired with new confirmation on both endpoints")
    }
    func testCancelMidTransferRemovesPartialAndAllowsRetry() async throws {
        let (left, right, root) = try await peers()
        try await pair(left, right)
        let source = root.appendingPathComponent("large.bin")
        try Data(repeating: 91, count: 16 * 1024 * 1024).write(to: source)
        XCTAssertTrue(left.sendFiles([try FileReference(url: source)], to: right.localID))
        try await waitUntil("Offer") { !right.receiveRequests.isEmpty }
        await right.respondToReceive(right.receiveRequests[0], destination: root)
        try await waitUntil("Incremental progress") { (right.tasks.first?.completedBytes ?? 0) > 0 }
        let job = try XCTUnwrap(right.tasks.first)
        XCTAssertLessThan(job.completedBytes, job.totalBytes)
        let staging = try XCTUnwrap(right.history.first?.stagingPath)
        right.cancelTransfer(job.id)
        try await waitUntil("Cancellation must finish on both peers") { right.jobs[job.id]?.state.terminal == true && left.jobs[job.id]?.state.terminal == true }
        XCTAssertEqual(right.jobs[job.id]?.state, .cancelled)
        XCTAssertNotEqual(left.jobs[job.id]?.state, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging))
        XCTAssertTrue(right.jobs[job.id]?.receivedPaths.isEmpty == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        left.retry(try XCTUnwrap(left.jobs[job.id]))
        XCTAssertEqual(left.draftFiles.count, 1)
    }
    func testSchemaFiveMigrationAndInterruptedReceiveCleanup() async throws {
        let root = try directory(), dataDirectory = root.appendingPathComponent("data")
        let database = try WorkspaceDatabase(directory: dataDirectory)
        var old = WorkspaceData(); old.version = 5; old.notes = [NoteDocument(title: "keep", text: "original")]
        try database.save(old)
        let store = WorkspaceStore(directory: dataDirectory)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion); XCTAssertEqual(store.data.notes, old.notes)
        XCTAssertTrue(VaultRecord(dataDirectory.appendingPathComponent("workspace-v5-backup.json")).exists())
        var record = LANTransferRecord(deviceID: "peer", deviceName: "peer", outgoing: false, state: .transferring)
        let staging = root.appendingPathComponent(".HappyLauncher-\(record.id).partial")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        try Data("partial".utf8).write(to: staging.appendingPathComponent("partial"))
        record.stagingPath = staging.path
        store.update { $0.transferHistory = [record] }
        let controller = DeviceController(store: store, directory: dataDirectory, identity: try await LANIdentityMaterial.generate())
        try await controller.start(port: 0, advertise: false)
        defer { controller.stop() }
        XCTAssertEqual(controller.history.first?.state, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testPairRejectionAfterLocalConfirmationAndRuntimeLease() async throws {
        let (left, right, root) = try await peers()
        let duplicate = DeviceController(store: left.store, directory: root.appendingPathComponent("a"), identity: try await LANIdentityMaterial.generate())
        do { try await duplicate.start(port: 0, advertise: false); XCTFail("Same data directory must not start twice") } catch {}
        XCTAssertTrue(left.enabled); XCTAssertTrue(left.settings.enabled)
        right.beginPairing()
        left.connect(LANAddress(host: "127.0.0.1", port: right.listenPort), pairing: true)
        try await waitUntil("Pairing requests") { !left.pairRequests.isEmpty && !right.pairRequests.isEmpty }
        left.confirmPair(left.pairRequests[0], accept: true)
        try await waitUntil("Local confirmation") { left.pairRequests.first?.accepted == true }
        left.confirmPair(left.pairRequests[0], accept: false)
        try await waitUntil("Both pairing prompts must close after rejection") { left.pairRequests.isEmpty && right.pairRequests.isEmpty }
        XCTAssertTrue(left.devices.isEmpty); XCTAssertTrue(right.devices.isEmpty)
    }

}
