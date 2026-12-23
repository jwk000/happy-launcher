import XCTest

@testable import HappyLauncher

@MainActor final class SkillTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skills-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let m = LauncherModel(directory: dir)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func tick(_ m: LauncherModel, _ count: Int = 1) async {
    for _ in 0..<count {
      await m.goals.tick()
      await m.engine.wait()
    }
  }
  func accept(_ m: LauncherModel) async throws {
    let job = try XCTUnwrap(m.goals.current)
    XCTAssertEqual(job.state, .decision)
    m.engine.accept(job.id, stepID: try XCTUnwrap(job.current).id)
    await m.engine.wait()
  }
  func plan(_ card: SkillCard, _ m: LauncherModel, seed: EngineData = [:]) throws -> EngineRun {
    var run = EngineRun(
      grants: try card.recipe.grants(m.engine.catalog), seed: seed, limit: 12, skill: card.recipe)
    run.materialFingerprint = try card.recipe.prep?.snapshot(m.handoff.selection)
    return run
  }
  func testPortableTemplatesAndImport() throws {
    for item in SkillCard.templates {
      let bytes = try EngineJSON.encode(item, pretty: true)
      XCTAssertEqual(try SkillCard.parse(bytes), item)
      var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
      json["script"] = "exit 1"
      XCTAssertThrowsError(try SkillCard.parse(JSONSerialization.data(withJSONObject: json)))
    }
    XCTAssertThrowsError(try SkillCard.parse(Data(repeating: 0, count: 65537)))
    var card = SkillCard.templates[0]
    card.version = 2
    XCTAssertThrowsError(try card.validate())
    card = SkillCard.templates[2]
    card.recipe.prep?.destination = .device
    XCTAssertThrowsError(try card.validate())
    card = SkillCard.templates[2]
    card.recipe.prep?.actions[0].rule = .regex
    XCTAssertThrowsError(try card.validate())
  }
  func testStoreIsolationAndRecovery() throws {
    let m = try fresh()
    let lib = m.skills
    let original = lib.space
    let a = try lib.save(SkillCard.templates[0])
    XCTAssertThrowsError(try lib.save(a.card))
    var card = a.card
    card.name = "开工"
    let b = try lib.save(card, editing: a.id)
    XCTAssertEqual(b.id, a.id)
    try lib.pin(b.id)
    XCTAssertTrue(SkillLibrary(m).items[0].pinned)
    let other = Workspace(name: "另一个")
    m.store.update {
      $0.workspaces.append(other)
      $0.activeWorkspaceID = other.id
    }
    XCTAssertTrue(lib.items.isEmpty)
    try lib.save(card)
    m.store.update { $0.activeWorkspaceID = original }
    XCTAssertEqual(lib.items.first?.id, a.id)
    try lib.remove(a.id)
    XCTAssertTrue(lib.items.isEmpty)
    let data = Data("broken".utf8)
    try VaultRecord(lib.url).write(data)
    let bad = SkillLibrary(m)
    XCTAssertThrowsError(try bad.save(card))
    XCTAssertEqual(try VaultRecord(lib.url).read(), data)
  }
  func testComposeAndDependencies() throws {
    let m = try fresh()
    var r = SkillCard.templates[0].recipe
    try r.append(SkillCard.templates[4].recipe)
    try r.append(SkillCard.templates[4].recipe)
    XCTAssertEqual(r.count, 4)
    XCTAssertThrowsError(try r.append(.init(minutes: 50, nodes: [.init("core.focus")])))
    XCTAssertThrowsError(try r.append(SkillCard.templates[2].recipe))
    let args = try r.inputs(r.grants(m.engine.catalog))
    XCTAssertTrue(args.isEmpty)
    var upstream = SkillNode(EngineGrant(.git))
    upstream.upstream = true
    var receive = SkillRecipe(nodes: [upstream])
    XCTAssertThrowsError(try receive.grants(m.engine.catalog))
    receive.nodes.insert(SkillNode(EngineGrant(.selection)), at: 0)
    XCTAssertTrue(try receive.grants(m.engine.catalog)[1].tool.confirmation)
    receive.nodes[1].sources = ["path": "input.path"]
    XCTAssertThrowsError(try receive.inputs(receive.grants(m.engine.catalog)))
    var bad = SkillRecipe(nodes: [.init("core.note")])
    bad.nodes[0].sources = ["text": "core.today.count"]
    XCTAssertThrowsError(try bad.validate())
    bad.nodes.insert(.init("core.today"), at: 0)
    XCTAssertThrowsError(try bad.inputs(bad.grants(m.engine.catalog)))
  }
  func testPluginFingerprintPinned() throws {
    let m = try fresh()
    let lib = m.engine.library
    let card = SkillCard.templates[1]
    XCTAssertThrowsError(try m.skills.save(card))
    for p in EnginePlugin.examples.prefix(2) {
      try lib.install(p)
      try lib.enable(p.id, true)
    }
    try m.skills.save(card)
    var changed = EnginePlugin.examples[1]
    changed.script = "echo test"
    try lib.install(changed, replacing: true)
    try lib.enable(changed.id, true)
    XCTAssertThrowsError(try card.recipe.grants(m.engine.catalog))
  }
  func testLearningAndPreviewPrivacy() async throws {
    let m = try fresh()
    let h = m.engine
    let g = try XCTUnwrap(h.catalog.first { $0.id == "core.note" })
    let secret = "private:/Users/secret?k=secret"
    XCTAssertTrue(m.memory.setModel("fixture"))
    h.transport = { p in
      if p.options.contains("core.note") {
        return .init(
          tool: "core.note", reason: "秘密说明", bindings: [.init(input: "text", source: "input.title")]
        )
      }
      return .init(tool: "finish", reason: "秘密结论")
    }
    for n in 1...2 {
      try h.start(
        "秘密目标", run: EngineRun(grants: [g], seed: ["title": .string(secret)], model: "fixture"))
      await tick(m)
      try await accept(m)
      await tick(m)
      XCTAssertEqual(m.goals.current?.state, .finished)
      XCTAssertEqual(m.skills.picks().count, n - 1)
    }
    let r = try XCTUnwrap(m.skills.picks().first?.card)
    let data =
      EngineJSON.show(r) + String(decoding: try VaultRecord(m.memory.url).read(), as: UTF8.self)
    for value in [secret, "秘密", "/Users/"] { XCTAssertFalse(data.contains(value)) }
    XCTAssertEqual(try r.recipe.inputs(r.recipe.grants(h.catalog)), ["title": .string])
    try m.skills.save(r)
    let second = LauncherModel(directory: m.dataDirectory)
    XCTAssertEqual(second.skills.picks().first?.saved, second.skills.items.first?.id)
    let run = try plan(r, second, seed: ["title": .string("new title")])
    XCTAssertNil(run.model)
    try second.engine.start("重放", run: run)
    await tick(second)
    XCTAssertEqual(second.goals.current?.engine?.pending?.bindings.first?.source, "input.title")
    try await accept(second)
    await tick(second)
    XCTAssertEqual(second.store.data.notes.first?.text, "new title")
  }
  func testFailedCancelledAndReviewIgnored() async throws {
    let m = try fresh()
    let card = SkillCard(
      name: "仅测试", recipe: .init(nodes: [.init("core.note"), .init("core.today")]))
    let r = try plan(card, m, seed: ["text": .string("x")])
    try m.engine.start("测试", run: r)
    await tick(m)
    let first = try XCTUnwrap(m.goals.current)
    m.engine.skip(first.id, stepID: first.current!.id)
    await tick(m)
    let review = try XCTUnwrap(m.goals.current)
    XCTAssertEqual(review.current?.op, .review)
    XCTAssertEqual(review.engine?.status.count, 1)
    m.goals.decide(review.id, stepID: review.current!.id)
    XCTAssertNil(SkillRecipe.learned(m.goals.current!))
    try m.engine.start("取消", run: r)
    m.goals.change(m.goals.current!.id, to: .cancelled)
    XCTAssertNil(SkillRecipe.learned(m.goals.current!))
    XCTAssertNil(m.memory.profile.patterns)
  }
  func testDailyLearningAndOptOut() throws {
    let m = try fresh()
    let mem = m.memory
    let lib = m.skills
    let now = Date()
    for n in 0...1 {
      let stamp = now.addingTimeInterval(Double(n - 1) * 900)
      mem.record(.recap, now: stamp)
      mem.record(.focus, minutes: 35, now: stamp.addingTimeInterval(15))
    }
    XCTAssertTrue(
      lib.picks(now).contains { $0.card.recipe.nodes.map(\.id) == ["core.recap", "core.focus"] })
    let count = mem.profile.sampleCount
    mem.update { $0.learning = false }
    mem.learn(SkillCard.templates[0].recipe)
    mem.record(.focus, minutes: 45)
    XCTAssertEqual(mem.profile.sampleCount, count)
    XCTAssertTrue(lib.picks().isEmpty)
    mem.clear()
    XCTAssertNil(mem.profile.patterns)
    XCTAssertTrue(mem.profile.habits.isEmpty)
  }
  func testContextAndInvoke() throws {
    let m = try fresh()
    let lib = m.skills
    let mem = m.memory
    let s = try lib.save(SkillCard.templates[0])
    let tidy = try lib.save(SkillCard.templates[2])
    XCTAssertTrue(m.planner.save(PlanItem(title: "待办")))
    XCTAssertEqual(lib.picks(suggestions: true).first?.saved, s.id)
    try m.handoff.insert([.init(.text("hello"), "test")])
    let first = try XCTUnwrap(lib.picks(suggestions: true).first)
    XCTAssertEqual(first.saved, tidy.id)
    mem.hide(first.hintID, until: .distantFuture)
    XCTAssertEqual(lib.picks(suggestions: true).first?.saved, s.id)
    mem.update { $0.proactive = false }
    XCTAssertTrue(lib.picks(suggestions: true).isEmpty)
    m.assistant.suggest("小乐，帮我运行技能「晨间简报」")
    XCTAssertEqual(lib.match(try XCTUnwrap(m.assistant.skillQuery)).first?.id, s.id)
    XCTAssertTrue(m.goals.jobs.isEmpty)
  }
  func testHandoffSelectionGuardAndReuse() async throws {
    let m = try fresh()
    var card = SkillCard.templates[2]
    try card.recipe.append(.init(nodes: [.init("core.note")]))
    try m.handoff.insert([.init(.text("  A\nB\nA\n\n"), "test")])
    let run = try plan(card, m)
    try m.engine.start("first", run: run)
    await tick(m)
    try m.handoff.insert([.init(.text("unrelated"), "other")])
    try await accept(m)
    XCTAssertEqual(m.goals.current?.engine?.status.first?.status, .failure)
    XCTAssertThrowsError(try m.engine.start("stale", run: run))
    m.handoff.selected = [m.handoff.items[0].id]
    try m.engine.start("fresh", run: try plan(card, m))
    await tick(m)
    try await accept(m)
    await tick(m)
    XCTAssertEqual(m.goals.current?.engine?.pending?.tool, "core.note")
    try await accept(m)
    await tick(m)
    // TextRule preserves the original terminating newline.
    XCTAssertEqual(m.store.data.notes.first?.text, "A\nB\n")
    XCTAssertEqual(m.goals.current?.state, .finished)
  }
  func testLearnedLinkHasNoFileIdentityOrAddress() throws {
    let m = try fresh()
    var link = LinkRequest(.inspect)
    try link.bind(m.dataDirectory)
    var step = link.step
    step.receipt = .init(verdict: .verified, text: "secret")
    var job = GoalJob(workspace: m.goals.space, title: "secret", steps: [step])
    job.cursor = 1
    job.state = .finished
    let recipe = try XCTUnwrap(SkillRecipe.learned(job))
    let raw = EngineJSON.show(recipe)
    XCTAssertFalse(raw.contains("secret"))
    XCTAssertFalse(raw.contains(link.path))
    XCTAssertFalse(raw.contains(link.identity))
    XCTAssertEqual(try recipe.grants(m.engine.catalog).first?.link?.path, "")
  }
}
