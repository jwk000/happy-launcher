import AppKit
import XCTest
@testable import HappyLauncher

@MainActor
final class HandoffTests: XCTestCase {
    private func model() throws -> LauncherModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Handoff-\(UUID())")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return LauncherModel(directory:root)
    }
    private func wait(_ center: HandoffCenter) async throws {
        for _ in 0..<500 where center.busy { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertFalse(center.busy)
    }
    func testFlowPersistenceExcludesInputsAndBlocksMalformedRecipes() throws {
        let m = try model(), c = m.handoff
        let flow = HandoffFlow(name:"验收",steps:[.init(op:.text,rule:.regex,pattern:"([0-9]+)",replacement:"#$1")])
        try c.insert([.init(.text("confidential source"),"test")])
        try c.save(flow)
        let file = m.dataDirectory.appendingPathComponent("handoff-flows.json")
        XCTAssertFalse(try String(decoding: VaultRecord(file).read(), as: UTF8.self).contains("confidential source"))
        let other = HandoffCenter(m,directory:m.dataDirectory)
        XCTAssertEqual(other.saved,[flow])
        XCTAssertTrue(other.items.isEmpty)
        XCTAssertThrowsError(try other.save(.init(name:"验收",destination:.note)))
        XCTAssertThrowsError(try other.save(.init(name:"bad regex",steps:[.init(op:.text,rule:.regex,pattern:"(")])))
        try VaultRecord(file).write(Data("invalid".utf8))
        XCTAssertThrowsError(try HandoffCenter(m,directory:m.dataDirectory).save(flow))
        XCTAssertEqual(try String(decoding: VaultRecord(file).read(), as: UTF8.self),"invalid")
    }
    func testStableOrderAndSelectedSubsetPreviewDoesNotCreateNote() async throws {
        let m = try model(), c = m.handoff
        let a = HandoffItem(.text(" B \nA\n"),"A"), b = HandoffItem(.text(" A \n C"),"B")
        let before = m.store.data.notes.count
        try c.insert([a,.init(.text("hidden"),"unused"),b])
        c.move(b,by:-2); c.selected = [a.id,b.id]
        var flow = HandoffFlow.samples[1]; flow.destination = .note
        c.run(flow,preview:true); try await wait(c)
        XCTAssertEqual(m.store.data.notes.count,before)
        XCTAssertEqual(c.items.count,4)
        guard case .text(let value) = try XCTUnwrap(c.selection.first).content else {return XCTFail("no preview")}
        XCTAssertEqual(value,"A\nC\nB\n")
        c.route(.note); try await wait(c)
        XCTAssertEqual(m.store.data.notes.first?.text,value)
        XCTAssertEqual(m.store.data.notes.count,before+1)
        c.clear()
        XCTAssertTrue(c.selection.isEmpty); XCTAssertNil(c.last)
    }
    func testInvalidStepAndStoppedRunDoNotPublish() async throws {
        let m = try model(), c = m.handoff
        try c.insert([.init(.text("one"),"source")])
        c.run(.init(steps:[.init(op:.text,rule:.upper),.init(op:.ocr)]))
        XCTAssertTrue(c.status.contains("第 2 步"))
        c.run(.init(steps:[.init(op:.text,rule:.format)]))
        try await wait(c)
        XCTAssertTrue(c.status.contains("第 1 步"))
        c.run(HandoffFlow.samples[1]); c.cancel(); try await wait(c)
        XCTAssertTrue(c.status.contains("已停止"))
        XCTAssertEqual(c.items.count,1)
    }
    func testPathsFoldersAndCommandAreOnlyPrepared() async throws {
        let m = try model(), c = m.handoff
        let dirs = ["left","right"].map { m.dataDirectory.appendingPathComponent($0) }
        for url in dirs { try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true) }
        try c.insert(HandoffItem.files(dirs,source:"Finder"))
        c.route(.files); try await wait(c)
        XCTAssertEqual(m.comparisonDraft.mode,.folders)
        XCTAssertEqual(m.comparisonDraft.left?.location,dirs[0].path)
        XCTAssertEqual(m.comparisonDraft.right?.location,dirs[1].path)
        c.route(.device); try await wait(c); XCTAssertNil(c.draft)
        try c.insert([.init(.text("hello"),"input")])
        c.route(.command); try await wait(c)
        func inode(_ path: String) throws -> UInt64 {
            let attrs = try FileManager.default.attributesOfItem(atPath:path)
            return try XCTUnwrap(attrs[.systemFileNumber] as? NSNumber).uint64Value
        }
        XCTAssertEqual(try m.commands.input.files.map(inode),try dirs.map { try inode($0.path) })
        XCTAssertEqual(m.commands.input.text,"hello")
        XCTAssertFalse(m.commands.isRunning)
    }
    func testServiceClipboardFormatsAndSensitiveInputs() throws {
        let m = try model(), c = m.handoff
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("test",forType:.string)
        XCTAssertEqual(try c.read(board,source:"service").first?.label,"test")
        board.setString("private",forType:.init("org.nspasteboard.ConcealedType"))
        XCTAssertThrowsError(try c.read(board,source:"service"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([m.dataDirectory as NSURL]))
        XCTAssertEqual(try c.read(board,source:"service").first?.kind,.file)
        board.clearContents()
        let image = try ToolImage.finish(ToolImage.bitmap(24,25),name:"Fixture")
        board.setData(try image.encoded(),forType:.png)
        XCTAssertEqual(try c.read(board,source:"service").first?.detail,"24 × 25")
    }
    func testAtomicLimitsAndImageSteps() throws {
        let m = try model(), c = m.handoff
        try c.insert([.init(.text("first"),"a")])
        XCTAssertThrowsError(try c.insert((1...100).map { .init(.text(String($0)),"b") }))
        XCTAssertEqual(c.items.count,1)
        let image = try ToolImage.finish(ToolImage.bitmap(48,30),name:"Fixture")
        let a = HandoffItem(.image(image),"a")
        XCTAssertThrowsError(try HandoffStep(op:.diff).apply([a]))
        let resized = try HandoffStep(op:.resize,edge:24).apply([a])
        XCTAssertEqual(resized.first?.detail,"24 × 15")
        let diff = try HandoffStep(op:.diff).apply([a,a])
        XCTAssertTrue(diff[0].source.contains("0.000%"))
    }
    func testNewShortcutDefaultsAndDisable() throws {
        let suite = "flow.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,handoff:true),.controlOptionJ)
        defaults.set("disabled",forKey:"handoffShortcut")
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,handoff:true),.disabled)
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,shot:true),.controlOptionA)
    }
}
