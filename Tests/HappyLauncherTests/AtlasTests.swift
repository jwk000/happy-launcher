import NaturalLanguage
import XCTest

@testable import HappyLauncher

@MainActor final class AtlasTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let m = LauncherModel(directory: dir)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func testMultilingualCodeMap() throws {
    let a = try XCTUnwrap(
      AtlasCode.read(
        "import Foundation\nstruct App {\nfunc run() { preload() }\n// func hidden() {}\n}",
        ext: "swift"))
    XCTAssertEqual(a.imports, ["Foundation"])
    XCTAssertEqual(a.symbols.map(\.name), ["App", "run"])
    XCTAssertEqual(a.symbols.last?.line, 3)
    let b = try XCTUnwrap(AtlasCode.read("use std::fs;\npub fn preload() {}", ext: "rs"))
    XCTAssertEqual(b.symbols.first?.name, "preload")
    let file = AtlasFile(path: "a.swift", code: a)
    XCTAssertEqual(file.linked([file, AtlasFile(path: "b.rs", code: b)]).map(\.path), ["b.rs"])
    let lua = try XCTUnwrap(
      AtlasCode.read("local m=require('pkg.util')\nfunction Panel:show() end", ext: "lua"))
    XCTAssertEqual(lua.imports, ["pkg.util"])
    XCTAssertEqual(lua.symbols.first?.name, "Panel:show")
    let cs = try XCTUnwrap(
      AtlasCode.read(
        "using System;\npublic class Panel {\npublic bool Show() { return true; }\n}", ext: "cs"))
    XCTAssertEqual(cs.symbols.map(\.name), ["Panel", "Show"])
    XCTAssertNil(AtlasCode.read("never()", ext: "exe"))
  }
  func testOptInAndIncremental() async throws {
    let m = try fresh()
    let base = m.knowledge
    let dir = m.dataDirectory.appendingPathComponent("src")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func write(_ file: String, _ body: String) throws {
      try Data(body.utf8).write(to: dir.appendingPathComponent(file), options: .atomic)
    }
    try write("read.md", "alpha")
    try write("ui.lua", "function test() end")
    try write("data.swift", "func a() {}")
    let p = try base.create("A", folder: KnowledgeRoot(dir))
    try await base.refresh(p.id, source: .folder)
    XCTAssertEqual(try base.project(p.id).scan?.pages.count, 1)
    try base.edit(p.id) {
      $0.includeCode = true
      $0.autoIndex = true
    }
    await base.pulse()
    let next = try base.project(p.id)
    XCTAssertEqual(next.scan?.files.count, 2)
    XCTAssertEqual(next.scan?.delta?.added, 2)
    XCTAssertEqual(next.scan?.delta?.reused, 1)
    try write("read.md", "bravo")
    try FileManager.default.removeItem(at: dir.appendingPathComponent("ui.lua"))
    try write("extra.rst", "more")
    await base.pulse()
    let updated = try base.project(p.id)
    XCTAssertEqual(updated.scan?.delta, .init(added: 1, changed: 1, removed: 1, reused: 1))
    XCTAssertTrue(updated.scan?.pages.contains { $0.text == "bravo" } == true)
    try base.edit(p.id) { $0.autoIndex = false }
    try write("read.md", "ignored")
    await base.pulse()
    XCTAssertFalse(try base.hits(base.project(p.id)).contains { $0.text == "ignored" })
    let second = ProjectKnowledge(m)
    XCTAssertEqual(second.current?.scan?.files.count, 1)
    try base.edit(p.id) { $0.directory(nil) }
    XCTAssertNil(base.current?.includeCode)
    XCTAssertNil(base.current?.autoIndex)
    XCTAssertNil(base.current?.scan)
  }
  func testVectorReuseAndIsolation() async throws {
    let m = try fresh()
    let k = m.knowledge
    let p = try k.create("A", guide: "冷启动性能优化。首屏贴图按需加载，避免阻塞。")
    _ = try k.create("B", guide: "其他项目正文隐私")
    let q = "怎样缩短打开应用时的等待？"
    let one = try await k.ask(p.id, q)
    let two = try await k.ask(p.id, q)
    XCTAssertTrue(one.passages.first?.quote.contains("按需加载") == true)
    if NLEmbedding.sentenceEmbedding(for: .simplifiedChinese) != nil {
      XCTAssertGreaterThan(one.dimensions, 0)
      XCTAssertGreaterThan(two.reused, 0)
      XCTAssertEqual(two.computed, 0)
    }
    XCTAssertFalse(two.passages.contains { $0.quote.contains("其他项目") })
    try k.edit(p.id) { $0.guide = "冷启动优化 · 分批读取素材" }
    let newer = try await k.ask(p.id, q)
    XCTAssertFalse(newer.passages.contains { $0.quote.contains("阻塞") })
    XCTAssertEqual(newer.reused, 0)
    try k.edit(p.id) { $0.guide = "" }
    let empty = try await k.ask(p.id, "无关问题")
    XCTAssertTrue(empty.passages.isEmpty)
  }
  func testCitationBoundaries() throws {
    let hit = KnowledgeHit(
      kind: .file, key: "file.md", title: "启动", detail: "ignored", text: "私有内容不应全量发送")
    let passage = AtlasPassage(hit: hit, quote: "首屏贴图延迟加载。", line: 12, similarity: 0.8, score: 100)
    let packet = AtlasPacket(model: "test-model", question: "如何优化启动", passages: [passage])
    let req = try packet.request("fake")
    XCTAssertEqual(req.url?.host, "api.openai.com")
    XCTAssertFalse(String(decoding: req.httpBody!, as: UTF8.self).contains("私有内容"))
    func response(_ n: Int, _ text: String) throws -> Data {
      let claim = AtlasClaim(answer: "优化贴图", source: n, quote: text)
      let raw = EngineJSON.show(["claims": [claim]])
      return try JSONSerialization.data(withJSONObject: [
        "status": "completed",
        "output": [["type": "message", "content": [["type": "output_text", "text": raw]]]],
      ])
    }
    XCTAssertEqual(try packet.decode(response(1, "贴图延迟加载")).count, 1)
    XCTAssertThrowsError(try packet.decode(response(0, "贴图延迟加载")))
    XCTAssertThrowsError(try packet.decode(response(1, "不存在的证据")))
    XCTAssertThrowsError(try packet.decode(response(2, "贴图延迟加载")))
    XCTAssertThrowsError(try packet.decode(Data("{}".utf8)))
  }
  func testExperienceUsesOnlyNewProject() async throws {
    let m = try fresh()
    let k = m.knowledge
    let h = m.engine
    let a = try k.create("A")
    let b = try k.create("B")
    let c = try k.create("C")
    let card = SkillCard(name: "check", recipe: .init(nodes: [.init("core.today")]))
    try h.start(
      "旧工作内容",
      run: EngineRun(
        grants: try card.recipe.grants(h.catalog), limit: 12, skill: card.recipe, project: a.binding
      ))
    for _ in 0..<2 {
      await m.goals.tick()
      await h.wait()
    }
    XCTAssertTrue(k.experiences(from: c.id, to: b.id, filter: "").isEmpty)
    let original = try XCTUnwrap(k.experiences(from: a.id, to: b.id, filter: "").first)
    let transferred = try k.transfer(original, to: b.id)
    XCTAssertFalse(EngineJSON.show(transferred.card).contains("旧工作内容"))
    XCTAssertTrue(k.jobs(b).isEmpty)
    XCTAssertTrue(k.experiences(from: a.id, to: a.id, filter: "").isEmpty)
    try k.remove(a.id)
    XCTAssertThrowsError(try k.transfer(original, to: b.id))
  }
  func testGuideEnforcesPrerequisitesAndExternalInputs() throws {
    let m = try fresh()
    let k = m.knowledge
    let a = try k.create("A", guide: "发布前先核对 Git 和变更清单。")
    let note = SkillCard(name: "发布归档", recipe: .init(nodes: [.init("core.note")]))
    XCTAssertThrowsError(try k.makePlan(a, card: note, question: "发布", reason: "test"))
    try k.edit(a.id) { $0.repository(try KnowledgeRoot(m.dataDirectory)) }
    let r = try k.makePlan(k.project(a.id), card: note, question: "发布", reason: "test").card.recipe
    XCTAssertEqual(r.nodes.map(\.id), ["link.git", "link.changes", "core.note"])
    let tools = try r.grants(m.engine.catalog)
    XCTAssertEqual(try r.inputs(tools), ["text": .string])
    XCTAssertTrue(tools[2].tool.confirmation)
    XCTAssertTrue(m.goals.jobs.isEmpty)
    try k.edit(a.id) { $0.guide = "发布前无需检查 Git。" }
    let simple = try k.makePlan(k.project(a.id), card: note, question: "发布", reason: "test")
    XCTAssertEqual(simple.card, note)
  }
  func testTimeline() throws {
    let m = try fresh()
    let k = m.knowledge
    let a = try k.create("A")
    let b = try k.create("B")
    let now = Date()
    try k.record("旧决策", in: a.id, date: now.addingTimeInterval(-500))
    try k.record("新决策", in: a.id, date: now)
    try k.record("B 的决策", in: b.id, date: now)
    XCTAssertEqual(k.events([a.id]).map(\.text), ["新决策", "旧决策"])
    XCTAssertEqual(k.events([a.id, b.id], since: now.addingTimeInterval(-100)).count, 2)
    XCTAssertEqual(k.events([a.id, b.id], filter: "旧").count, 1)
    XCTAssertEqual(ProjectKnowledge(m).events([a.id]).count, 2)
    XCTAssertThrowsError(try k.record("", in: a.id))
    let other = Workspace(name: "其他")
    m.store.update {
      $0.workspaces.append(other)
      $0.activeWorkspaceID = other.id
    }
    XCTAssertTrue(k.events([a.id, b.id]).isEmpty)
  }
}
