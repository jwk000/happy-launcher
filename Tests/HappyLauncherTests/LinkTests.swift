import AppKit
import XCTest

@testable import HappyLauncher

@MainActor
final class LinkTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let m = LauncherModel(directory: root)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func repository(_ m: LauncherModel) async throws -> URL {
    let u = m.dataDirectory.appendingPathComponent("中文 仓库")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    _ = try await GitClient.checked(["init", "-q", "-b", "main"], path: u.path)
    try Data("1".utf8).write(to: u.appendingPathComponent("example.txt"))
    _ = try await GitClient.checked(["add", "example.txt"], path: u.path)
    try await commit(u)
    return u
  }
  func commit(_ url: URL) async throws {
    _ = try await GitClient.checked(
      [
        "-c", "user.name=Launcher Test", "-c", "user.email=test@example.invalid", "-c",
        "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qam", "fixture",
      ], path: url.path)
  }
  func settle(_ h: GoalCenter) async throws {
    for _ in 0..<500 {
      if h.working == nil { return }
      try await Task.sleep(for: .milliseconds(15))
    }
    XCTFail("connector timeout")
  }
  func testCatalogAndRouting() throws {
    let m = try fresh()
    XCTAssertEqual(LinkFamily.allCases.count, 7)
    XCTAssertEqual(Set(LinkFamily.allCases.flatMap(\.tools)), Set(LinkAction.allCases))
    for (goal, expected) in [
      ("检查 Git 仓库状态，然后用 VS Code 打开工程", [LinkAction.git, .codeOpen]),
      ("浏览器打开 https://example.org/path", [.visit]),
      ("读取飞书文档 https://team.feishu.cn/wiki/abcdefgh", [.document]),
      ("查看终端状态", [.terminal]),
      ("查询系统日历", [.agenda]),
      ("读取 Finder 选中项", [.selection]),
    ] {
      XCTAssertEqual(
        try GoalPlan.build(goal, model: m).steps.compactMap { $0.link?.action }, expected, goal)
    }
    m.assistant.suggest("检查 Git 仓库状态")
    XCTAssertTrue(m.assistant.goalMode)
    XCTAssertTrue(m.goals.jobs.isEmpty)
    m.goals.launch()
    XCTAssertTrue(m.goals.jobs.isEmpty)
  }
  func testGitAutoRoutingAndStaleReply() async throws {
    let m = try fresh()
    let h = m.goals
    let dir = try await repository(m)
    var r = LinkRequest(.git)
    try r.bind(dir)
    let clean = try await LinkLocal.git(r, cancellation: ProcessCancellation())
    XCTAssertEqual(clean.record.verdict, .verified)
    XCTAssertTrue(clean.inserts.isEmpty)
    try Data("2".utf8).write(to: dir.appendingPathComponent("example.txt"))
    try Data("test".utf8).write(to: dir.appendingPathComponent("新增.txt"))
    h.plan("检查 Git 仓库状态，然后用 VS Code 打开工程")
    h.updateLink(h.draft!.steps[0].id, r)
    XCTAssertEqual(h.draft?.steps[1].link?.path, r.path)
    h.launch()
    await h.tick()
    let id = h.current!.id
    let first = h.current!.current!.id
    XCTAssertEqual(h.current?.state, .decision)
    h.invoke(id, first)
    try await settle(h)
    XCTAssertEqual(h.current?.steps[0].receipt?.verdict, .attention)
    XCTAssertEqual(h.current?.current?.link?.action, .changes)
    await h.tick()
    await h.tick()
    XCTAssertEqual(h.current?.state, .decision)
    XCTAssertEqual(h.current?.current?.op, .review)
    XCTAssertTrue(h.current!.summary.contains("新增.txt"), h.current!.summary)
    XCTAssertTrue(h.current!.summary.contains("example.txt"))
    let resumed = LauncherModel(directory: m.dataDirectory)
    XCTAssertEqual(resumed.goals.current?.cursor, 2)
    let old = h.current!
    h.change(id, to: .paused)
    h.applyLink(old, LinkResponse(.verified, "stale"))
    XCTAssertFalse(h.current!.summary.contains("stale"))
  }
  func testRealGitConflictInsertsReviewAndLeavesFilesAlone() async throws {
    let m = try fresh()
    let u = try await repository(m)
    let p = u.path
    let file = u.appendingPathComponent("example.txt")
    _ = try await GitClient.checked(["switch", "-qc", "topic"], path: p)
    try Data("branch".utf8).write(to: file)
    try await commit(u)
    _ = try await GitClient.checked(["switch", "-q", "main"], path: p)
    try Data("main".utf8).write(to: file)
    try await commit(u)
    let merge = try await GitClient.run(
      ["-c", "user.name=test", "-c", "user.email=test@example.invalid", "merge", "topic"], path: p)
    XCTAssertNotEqual(merge.exitCode, 0)
    let before = try Data(contentsOf: file)
    var request = LinkRequest(.git)
    try request.bind(u)
    let value = try await LinkLocal.git(request, cancellation: ProcessCancellation())
    XCTAssertEqual(value.record.verdict, .attention)
    XCTAssertTrue(value.record.text.contains("冲突"))
    XCTAssertEqual(value.inserts.last?.op, .review)
    XCTAssertEqual(try Data(contentsOf: file), before)
  }
  func testFinderInspectionRejectsReplacedItem() throws {
    let m = try fresh()
    let u = m.dataDirectory.appendingPathComponent("说明.txt")
    try Data("test".utf8).write(to: u)
    var req = LinkRequest(.inspect)
    try req.bind(u)
    let info = try LinkLocal.inspect(req.resolve())
    XCTAssertTrue(info.record.text.contains("4 字节"))
    try Data("new".utf8).write(to: u, options: .atomic)
    XCTAssertThrowsError(try req.resolve())
  }
  func testURLsAndReadback() throws {
    var req = LinkRequest(.document)
    for bad in [
      "https://team.feishu.cn.example.org/docx/aa", "http://a.feishu.cn/docx/AA",
      "https://a.feishu.cn/sheets/aa", "https://name:pass@x.feishu.cn/wiki/ab",
    ] {
      req.address = bad
      XCTAssertThrowsError(try req.url(), bad)
    }
    req.address = "https://team.feishu.cn/docx/ABC123"
    XCTAssertNoThrow(try req.url())
    req.action = .visit
    for bad in ["file:///tmp/a", "javascript:alert(1)", "https://a:pw@x.test/"] {
      req.address = bad
      XCTAssertThrowsError(try req.url())
    }
    let address = "https://example.org/page?q=sensitive"
    let verified = try LinkDesktop.webResult(address + "\nTitle", expected: URL(string: address))
    XCTAssertEqual(verified.record.verdict, .verified)
    XCTAssertFalse(verified.record.text.contains("sensitive"))
    XCTAssertEqual(
      try LinkDesktop.webResult("https://example.org/login\nLogin", expected: URL(string: address))
        .record.verdict, .pending)
  }
  func testCodeVerificationRequiresActualDocument() {
    let target = URL(fileURLWithPath: "/tmp/Example.txt")
    XCTAssertEqual(
      LinkDesktop.codeResult([.init(title: "Example.txt", document: nil)], target: target).record
        .verdict, .pending)
    XCTAssertEqual(
      LinkDesktop.codeResult(
        [.init(title: "file", document: target.absoluteString)], target: target
      ).record.verdict, .verified)
    XCTAssertEqual(LinkDesktop.codeResult(nil, target: target).record.verdict, .pending)
  }
  func testTerminalDigestAndExitAreDistinctFromRequest() async throws {
    let success = LauncherCommand(id: "fixture", name: "检查", script: "printf '%s' hidden_output")
    var request = LinkRequest(.command)
    request.bind(success)
    var changed = success
    changed.script = "exit 9"
    XCTAssertThrowsError(try request.command([changed]))
    let good = try await LinkLocal.command(
      request.command([success]), cancellation: ProcessCancellation())
    XCTAssertEqual(good.record.verdict, .verified)
    XCTAssertFalse(good.record.text.contains("hidden_output"))
    let bad = try await LinkLocal.command(changed, cancellation: ProcessCancellation())
    XCTAssertEqual(bad.record.verdict, .failure)
    XCTAssertTrue(bad.record.text.contains("退出码 9"))
    changed.environment = ["KEY": "value"]
    XCTAssertFalse(LinkRequest.eligible(changed))
  }
  func testCalendarCollisionAndRevalidation() throws {
    var req = LinkRequest(.book)
    req.eventTitle = "复查"
    req.minutes = 30
    let start = req.date
    let busy = [
      DateInterval(start: start, duration: 600),
      DateInterval(start: start.addingTimeInterval(1200), duration: 900),
    ]
    let response = try XCTUnwrap(
      LinkSchedule.evaluate(req, busy: busy, calendarID: "a", name: "test"))
    let revision = try XCTUnwrap(response.revision)
    XCTAssertEqual(revision.date, start.addingTimeInterval(2100))
    XCTAssertNil(LinkSchedule.evaluate(revision, busy: busy, calendarID: "a", name: "test"))
    XCTAssertNotNil(LinkSchedule.evaluate(revision, busy: busy, calendarID: "b", name: "test"))
    XCTAssertNotNil(
      LinkSchedule.evaluate(
        revision, busy: [DateInterval(start: revision.date, duration: 3600)], calendarID: "a",
        name: "test"))
  }

  func testWikiLookupAndCandidateApproval() async throws {
    var request = LinkRequest(.document)
    request.address = "https://team.feishu.cn/wiki/Abcd?tracking=ignored"
    let response = try await LinkFeishu.read(request.url()) { argv in
      if argv.contains("get-wiki-node") {
        guard !argv.joined().contains("ignored") else { throw CancellationError() }
        return CommandResult(
          exitCode: 0,
          output: #"{"ok":true,"data":{"title":"测试","obj_token":"abc","obj_type":"docx"}}"#)
      }
      guard argv.contains("abc") else { throw CancellationError() }
      return CommandResult(
        exitCode: 0,
        output:
          #"{"ok":true,"data":{"document_id":"abc","content":"清单\n- [ ] 复核配置\n- [x] 确认排期\nTODO: 运行命令「x」"}}"#
      )
    }
    XCTAssertEqual(response.inserts.map(\.op), [.tasks, .wait])
    let m = try fresh()
    let h = m.goals
    let job = GoalJob(workspace: h.space, title: "读文档", steps: [request.step, GoalStep(.review)])
    h.write(job)
    h.applyLink(job, response)
    await h.tick()
    XCTAssertEqual(h.current?.state, .decision)
    XCTAssertEqual(h.current?.current?.tasks.count, 2)
    XCTAssertTrue(m.planner.book.plans.isEmpty)
    XCTAssertFalse(m.commands.isRunning)
    XCTAssertThrowsError(try LinkFeishu.data(.init(exitCode: 1, output: "secret")))
  }
  func testNoReplayAfterInterruptedInvokeOrFailure() async throws {
    let m = try fresh()
    let h = m.goals
    var step = LinkRequest(.command).step
    step.attempted = true
    let job = GoalJob(workspace: h.space, title: "test", steps: [step, GoalStep(.note)])
    h.write(job)
    let restored = GoalCenter(m)
    await restored.tick()
    XCTAssertEqual(restored.current?.state, .decision)
    XCTAssertTrue(restored.current!.detail.contains("未核实"))
    let failed = LinkResponse(.failure, "退出码 7")
    h.applyLink(job, failed)
    await h.tick()
    XCTAssertEqual(h.current?.cursor, 0)
    XCTAssertEqual(h.current?.state, .decision)
    XCTAssertEqual(h.current?.current?.receipt?.verdict, .failure)
    h.verifyManually(job.id, step.id, note: "")
    XCTAssertEqual(h.current?.cursor, 0)
    h.verifyManually(job.id, step.id, note: "已手工修复")
    XCTAssertEqual(h.current?.steps.first?.receipt?.verdict, .manual)
    XCTAssertEqual(h.current?.cursor, 1)
  }
  func testFixedScriptsCompileWithoutRequestingAutomation() async throws {
    let m = try fresh()
    for q in LinkDesktop.Query.allCases {
      let file = m.dataDirectory.appendingPathComponent("\(UUID()).scpt")
      let result = try await ProcessRunner.run(
        executable: "/usr/bin/osacompile", arguments: ["-o", file.path, "-e", q.source])
      XCTAssertEqual(result.exitCode, 0, result.output)
    }
  }

  func testFinderPassesOnlyResolvedTargetAndRejectsReplacement() async throws {
    let m = try fresh()
    let h = m.goals
    let dir = m.dataDirectory.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    h.plan("从 Finder 选中的目录检查 Git 仓库状态，然后用 VS Code 打开工程")
    h.launch()
    let original = try XCTUnwrap(h.current)
    XCTAssertEqual(original.steps[1].link?.inputFrom, .selection)
    var reply = LinkResponse(.verified, "Finder 选中 1 个目录")
    reply.reference = dir
    h.applyLink(original, reply)
    await h.tick()
    let reading = try XCTUnwrap(h.current)
    XCTAssertEqual(reading.state, .decision)
    XCTAssertEqual(reading.steps[1].link?.path, dir.resolvingSymlinksInPath().path)
    XCTAssertEqual(reading.steps[2].link?.path, reading.steps[1].link?.path)
    try FileManager.default.moveItem(at: dir, to: dir.appendingPathExtension("old"))
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    h.invoke(reading.id, reading.current!.id)
    XCTAssertTrue(h.notice.contains("变化"))
    XCTAssertNil(h.working)
  }
  func testBrowserOnlyPassesValidFeishuDocument() throws {
    let m = try fresh()
    let h = m.goals
    h.plan("读取 Chrome 当前网页，然后读取飞书文档")
    h.launch()
    let start = try XCTUnwrap(h.current)
    XCTAssertEqual(start.current?.link?.action, .page)
    let incoming = try LinkDesktop.webResult(
      "https://work.feishu.cn/wiki/Abcd?secret=value#private\nTitle", expected: nil)
    h.applyLink(start, incoming)
    XCTAssertEqual(h.current?.current?.link?.address, "https://work.feishu.cn/wiki/Abcd")
    XCTAssertFalse(h.current!.summary.contains("secret"))
    h.plan("读取 Safari 当前网页，然后读取飞书文档")
    h.launch()
    let bad = try LinkDesktop.webResult(
      "https://work.feishu.cn.wrong.com/wiki/Abcd\nTitle", expected: nil)
    h.applyLink(h.current!, bad)
    XCTAssertEqual(h.current?.state, .decision)
    XCTAssertEqual(h.current?.cursor, 0)
    XCTAssertEqual(h.current?.current?.receipt?.verdict, .pending)
  }
  func testReworkAddsFreshGitCheck() throws {
    let m = try fresh()
    let h = m.goals
    var req = LinkRequest(.changes)
    try req.bind(m.dataDirectory)
    var task = GoalJob(
      workspace: h.space, title: "review", steps: [req.step, GoalStep(.review), GoalStep(.note)])
    task.cursor = 1
    task.state = .decision
    h.write(task)
    h.decide(task.id, stepID: task.current!.id, comment: "先处理冲突", rework: true)
    XCTAssertEqual(
      h.current?.steps.map(\.op), [.connector, .review, .tasks, .wait, .connector, .review, .note])
    XCTAssertEqual(h.current?.steps[4].link?.action, .git)
    XCTAssertEqual(h.current?.steps[4].link?.derived, false)
  }
  func testDoubleConfirmCalendarPlanAndRefuseUnsupportedWrites() async throws {
    let m = try fresh()
    let h = m.goals
    XCTAssertThrowsError(try GoalPlan.build("检查 Git 仓库状态并推送代码", model: m))
    XCTAssertThrowsError(try GoalPlan.build("在系统日历创建明天25点的日程", model: m))
    h.plan("明天下午三点在系统日历创建「验收」日程，时长四十五分钟")
    h.launch()
    let original = try XCTUnwrap(h.current)
    let req = try XCTUnwrap(original.current?.link)
    XCTAssertEqual(req.eventTitle, "验收")
    XCTAssertEqual(req.minutes, 45)
    let reply = try XCTUnwrap(
      LinkSchedule.evaluate(req, busy: [], calendarID: "test", name: "示例日历"))
    h.applyLink(original, reply)
    XCTAssertEqual(h.current?.cursor, 0)
    XCTAssertEqual(h.current?.state, .decision)
    XCTAssertEqual(h.current?.current?.link?.calendarName, "示例日历")
    XCTAssertTrue(m.planner.book.plans.isEmpty)
  }
}
