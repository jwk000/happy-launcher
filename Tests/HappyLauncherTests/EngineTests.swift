import AppKit
import XCTest

@testable import HappyLauncher

@MainActor final class EngineTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let m = LauncherModel(directory: root)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func tick(_ m: LauncherModel, _ times: Int = 1) async {
    for _ in 0..<times {
      await m.goals.tick()
      await m.engine.wait()
    }
  }
  func core(_ id: String) -> EngineGrant {
    EngineGrant(EngineTool.core.first { $0.id == "core." + id }!)
  }
  func testLibrary() throws {
    let m = try fresh()
    let h = m.engine
    XCTAssertEqual(h.catalog.count, 21)
    let l = h.library
    for p in EnginePlugin.examples {
      XCTAssertEqual(try EnginePlugin.parse(EngineJSON.show(p)), p)
      try l.install(p)
      XCTAssertThrowsError(try l.install(p))
      XCTAssertFalse(h.catalog.contains { $0.id == p.id })
      try l.enable(p.id, true)
      let g = try XCTUnwrap(h.catalog.first { $0.id == p.id })
      XCTAssertEqual(try PluginLibrary(directory: m.dataDirectory).resolve(g), p)
      try l.enable(p.id, false)
      try l.enable(p.id, true)
      XCTAssertThrowsError(try l.resolve(g))
      let other = EngineGrant(l.tools[0])
      try l.install(p, replacing: true)
      XCTAssertThrowsError(try l.resolve(other))
      XCTAssertFalse(l.tools[0].enabled)
      try l.remove(p.id)
      XCTAssertTrue(l.tools.isEmpty)
    }
    try VaultRecord(l.url).write(Data("invalid".utf8))
    let broken = PluginLibrary(directory: m.dataDirectory)
    XCTAssertThrowsError(try broken.install(EnginePlugin.examples[0]))
    XCTAssertEqual(try VaultRecord(l.url).read(), Data("invalid".utf8))
  }
  func testValidation() throws {
    var p = EnginePlugin.examples[0]
    let rule = try XCTUnwrap(p.rule)
    XCTAssertEqual(try rule.evaluate(["changed": .integer(3)]), rule.yes)
    XCTAssertEqual(try rule.evaluate(["changed": .integer(0)]), rule.no)
    for id in ["ask", "finish", "core.note", "link.page", "abc$", "abc def"] {
      p.id = id
      XCTAssertThrowsError(try p.validate())
    }
    p.id = "own.rule"
    p.rule?.no["title"] = .integer(1)
    XCTAssertThrowsError(try p.validate())
    var app = EnginePlugin.examples[2]
    app.script = "exit 1"
    XCTAssertThrowsError(try app.validate())
    XCTAssertThrowsError(try EngineRun(grants: [core("todo"), core("todo")]).validate())
    XCTAssertThrowsError(try EngineRun(grants: [core("note")], limit: 13).validate())
    XCTAssertThrowsError(
      try EngineJSON.check(
        ["text": .string(String(repeating: "a", count: 32769))], ["text": .string]))
    let run = EngineRun(
      grants: [core("note")], seed: ["count": .integer(1), "title": .string("test")])
    for source in ["s1.text", "input.count", "literal"] {
      XCTAssertThrowsError(
        try run.resolve(
          .init(tool: "core.note", reason: "test", bindings: [.init(input: "text", source: source)])
        ))
    }
    XCTAssertEqual(
      try run.resolve(
        .init(
          tool: "core.note", reason: "ok", bindings: [.init(input: "text", source: "input.title")])
      ).1, ["text": .string("test")])
  }
  func testBranchAndWrite() async throws {
    for has in [true, false] {
      let m = try fresh()
      if has { XCTAssertTrue(m.planner.save(.init(title: "今日事项"))) }
      var target = core("handoff")
      target.condition = "hasTasks"
      try m.engine.start("简报", run: .init(grants: [target, core("brief"), core("today")]))
      await tick(m, 3)
      let job = try XCTUnwrap(m.goals.current)
      XCTAssertEqual(job.engine?.status.count, 2)
      XCTAssertTrue(m.handoff.items.isEmpty)
      if has {
        XCTAssertEqual(job.state, .decision)
        m.engine.accept(job.id, stepID: job.current!.id)
        await m.engine.wait()
        m.engine.accept(job.id, stepID: job.current!.id)
        await m.engine.wait()
        await tick(m)
        XCTAssertEqual(m.handoff.items.count, 1)
      }
      XCTAssertEqual(m.goals.current?.state, .finished)
    }
  }
  func testScriptAndRevoke() async throws {
    let m = try fresh()
    let h = m.engine
    let l = h.library
    var p = EnginePlugin.examples[1]
    try l.install(p)
    try l.enable(p.id, true)
    let input: EngineData = ["title": .string("中 \"文\" ' $(echo test)")]
    try h.start("test", run: .init(grants: [EngineGrant(l.tools[0])], seed: input))
    await tick(m)
    let job = try XCTUnwrap(m.goals.current)
    XCTAssertEqual(job.state, .decision)
    try l.enable(p.id, false)
    h.accept(job.id, stepID: job.current!.id)
    await h.wait()
    XCTAssertTrue(m.goals.current!.engine!.revoked)
    XCTAssertEqual(m.goals.current?.state, .blocked)
    XCTAssertTrue(m.goals.current!.engine!.status.isEmpty)
    let out = try await EngineRunner.script(
      p, input: input, root: m.dataDirectory, token: ProcessCancellation())
    XCTAssertEqual(out.values, ["text": .string("交付记录 · 中 \"文\" ' $(echo test)")])
    for bad in [
      "echo '{\"text\":3}'", "echo '{\"text\":\"result\",\"extra\":true}'", "exit 1", "echo log",
    ] {
      p.script = bad
      do {
        _ = try await EngineRunner.script(
          p, input: input, root: m.dataDirectory, token: ProcessCancellation())
        XCTFail()
      } catch {}
    }
  }
  func testUpstreamProvenance() throws {
    let m = try fresh()
    for source in [LinkAction.selection, .page] {
      var sink = EngineGrant(source == .page ? LinkAction.document : .codeOpen)
      sink.useResult(true)
      let key = source == .page ? "url" : "path"
      let actual =
        source == .page
        ? "https://example.feishu.cn/docx/abc" : m.dataDirectory.resolvingSymlinksInPath().path
      var run = EngineRun(
        grants: [sink, EngineGrant(source)], seed: [key: .string("fake")], model: "fixture")
      XCTAssertTrue(m.memory.setModel("fixture"))
      try m.engine.validate(run)
      XCTAssertFalse(try EnginePrompt(goal: "test", run: run).options.contains(sink.id))
      run.status = [
        .init(
          choice: .init(tool: EngineGrant(source).id, reason: "ok"), status: .verified,
          values: [key: .string(actual)], note: "")
      ]
      let choice = run.localChoice()
      XCTAssertEqual(choice.bindings.first?.source, "s1." + key)
      let (grant, args) = try run.resolve(choice)
      XCTAssertTrue(grant.tool.confirmation)
      XCTAssertEqual(try grant.target(args)?.target, actual)
      var spoof = choice
      spoof.bindings[0].source = "input." + key
      XCTAssertThrowsError(try run.resolve(spoof))
    }
  }

  func testPromptAndResponse() throws {
    var run = EngineRun(
      grants: [core("today"), core("brief")], seed: ["title": .string("private-data")],
      model: "test")
    let packet = try EnginePrompt(goal: "demo", run: run)
    XCTAssertFalse(packet.input.contains("private-data"))
    XCTAssertEqual(packet.options, ["core.today", "finish", "ask"])
    run.share = true
    XCTAssertTrue(try EnginePrompt(goal: "demo", run: run).input.contains("private-data"))
    let r = try packet.request(key: "fixture")
    XCTAssertEqual(r.url?.host, "api.openai.com")
    XCTAssertFalse(String(decoding: r.httpBody!, as: UTF8.self).contains("private-data"))
    func data(_ id: String) throws -> Data {
      let payload = EngineJSON.show(EngineChoice(tool: id, reason: "ok"))
      return try JSONSerialization.data(withJSONObject: [
        "status": "completed",
        "output": [["type": "message", "content": [["type": "output_text", "text": payload]]]],
      ])
    }
    XCTAssertEqual(try packet.decode(data("core.today")).tool, "core.today")
    XCTAssertThrowsError(try packet.decode(data("core.note")))
    XCTAssertThrowsError(try packet.decode(Data("{}".utf8)))
  }
  func testModelSelectsAfterResultAndAsk() async throws {
    let m = try fresh()
    let h = m.engine
    XCTAssertTrue(m.memory.setModel("fixture"))
    XCTAssertTrue(m.planner.save(.init(title: "private-data")))
    h.transport = { p in
      XCTAssertFalse(p.input.contains("private-data"))
      if p.options.contains("core.today") { return .init(tool: "core.today", reason: "查待办") }
      if !p.input.contains("请继续") { return .init(tool: "ask", reason: "继续吗？") }
      if p.options.contains("core.brief") {
        XCTAssertTrue(p.input.contains("s1.titles"))
        return .init(
          tool: "core.brief", reason: "整理",
          bindings: [
            .init(input: "count", source: "s1.count"), .init(input: "titles", source: "s1.titles"),
          ])
      }
      return .init(tool: "finish", reason: "完成")
    }
    try h.start("简报", run: .init(grants: [core("brief"), core("today")], model: "fixture"))
    await tick(m, 2)
    let job = try XCTUnwrap(m.goals.current)
    XCTAssertEqual(job.engine?.pending?.tool, "ask")
    m.goals.change(job.id, to: .paused)
    m.goals.change(job.id, to: .running)
    await tick(m)
    XCTAssertEqual(m.goals.current?.state, .decision)
    h.answer(job.id, stepID: job.current!.id, text: "请继续")
    await tick(m, 2)
    XCTAssertEqual(m.goals.current?.engine?.status.count, 2)
    XCTAssertEqual(m.goals.current?.engine?.available["s2.hasTasks"], .boolean(true))
    XCTAssertEqual(m.goals.current?.state, .finished)
  }
  func testModelFailureAndFallback() async throws {
    let m = try fresh()
    let h = m.engine
    XCTAssertTrue(m.memory.setModel("fixture"))
    h.transport = { p in
      if p.options.contains("core.todo") {
        return .init(
          tool: "core.todo", reason: "测试失败",
          bindings: [.init(input: "title", source: "input.title")])
      }
      XCTAssertTrue(p.input.contains(LinkVerdict.failure.rawValue))
      XCTAssertFalse(p.input.contains("s1.taskID"))
      if p.options.contains("core.today") { return .init(tool: "core.today", reason: "回查") }
      return .init(tool: "finish", reason: "结束")
    }
    try h.start(
      "check",
      run: .init(
        grants: [core("todo"), core("today")], seed: ["title": .string("")], model: "fixture"))
    await tick(m)
    let job = try XCTUnwrap(m.goals.current)
    h.accept(job.id, stepID: job.current!.id)
    await h.wait()
    await tick(m, 2)
    XCTAssertEqual(m.goals.current?.engine?.status.map(\.status), [.failure, .verified])
    XCTAssertEqual(m.goals.current?.current?.op, .review)
  }
  func testModelForbidden() async throws {
    let m = try fresh()
    let h = m.engine
    XCTAssertTrue(m.memory.setModel("fixture"))
    h.transport = { _ in
      .init(
        tool: "core.note", reason: "写便签", bindings: [.init(input: "text", source: "input.text")])
    }
    let count = m.store.data.notes.count
    try h.start(
      "test", run: .init(grants: [core("today")], seed: ["text": .string("test")], model: "fixture")
    )
    await tick(m, 2)
    XCTAssertEqual(m.goals.current?.state, .blocked)
    XCTAssertEqual(m.goals.current?.engine?.calls, 1)
    XCTAssertEqual(m.store.data.notes.count, count)
  }
  func testRestartRequiresReview() async throws {
    let m = try fresh()
    try m.engine.start("test", run: .init(grants: [core("today"), core("brief")]))
    await tick(m)
    var j = try XCTUnwrap(m.goals.current)
    j.steps[j.cursor].attempted = true
    XCTAssertTrue(m.goals.write(j))
    let second = LauncherModel(directory: m.dataDirectory)
    await tick(second)
    XCTAssertEqual(second.goals.current?.state, .blocked)
    second.engine.reauthorize(j.id)
    await tick(second)
    XCTAssertEqual(second.goals.current?.state, .decision)
    XCTAssertEqual(second.goals.current?.engine?.calls, 1)
    second.engine.accept(j.id, stepID: j.current!.id)
    await second.engine.wait()
    await tick(second)
    XCTAssertEqual(second.goals.current?.engine?.calls, 2)
    XCTAssertEqual(second.goals.current?.state, .finished)
  }
  func testMissingDataAndLimit() async throws {
    for run in [
      EngineRun(grants: [core("today"), core("todo")]),
      EngineRun(grants: [core("today"), core("brief")], limit: 1),
    ] {
      let m = try fresh()
      try m.engine.start("test", run: run)
      await tick(m, 3)
      XCTAssertEqual(m.goals.current?.engine?.calls, run.limit == 1 ? 1 : 2)
      XCTAssertEqual(m.goals.current?.current?.op, .review)
    }
  }
}
