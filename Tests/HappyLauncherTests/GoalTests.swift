import AppKit
import XCTest

@testable import HappyLauncher

@MainActor
final class GoalTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("goals-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let m = LauncherModel(directory: root)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func testPreviewAndBranchOnReview() async throws {
    let m = try fresh()
    let h = m.goals
    m.assistant.suggest("持续任务：完成验收，比较两份配置和截图")
    XCTAssertTrue(m.assistant.goalMode)
    XCTAssertEqual(h.draft?.steps.map(\.op), [.files, .pictures, .review, .note])
    XCTAssertTrue(h.jobs.isEmpty)
    h.draft?.steps.remove(at: 1)
    h.launch()
    await h.tick()
    let job = try XCTUnwrap(h.current)
    XCTAssertEqual(job.state, .input)
    await h.attach(job.id, items: [.init(.text("12"), "a"), .init(.text("15"), "b")])
    await h.tick()
    await h.tick()
    let review = try XCTUnwrap(h.current?.current)
    XCTAssertEqual(review.op, .review)
    XCTAssertTrue(h.current!.summary.contains("15"))
    h.decide(job.id, stepID: review.id, comment: "检查数量", rework: true)
    await h.tick()
    let create = try XCTUnwrap(h.current?.current)
    XCTAssertEqual(create.tasks.first?.title, "检查数量")
    h.decide(job.id, stepID: review.id)
    XCTAssertEqual(h.current?.state, .decision)
    h.decide(job.id, stepID: create.id, lines: "核对数量")
    await h.tick()
    await h.tick()
    XCTAssertEqual(h.current?.state, .tracking)
    let reopened = LauncherModel(directory: m.dataDirectory)
    let other = reopened.goals
    XCTAssertEqual(other.current?.state, .tracking)
    reopened.planner.toggle(try XCTUnwrap(reopened.planner.book.plans.first?.id))
    await other.tick()
    await other.tick()
    XCTAssertEqual(other.current?.current?.op, .review)
    other.decide(job.id, stepID: other.current!.current!.id, comment: "通过")
    await other.tick()
    XCTAssertEqual(other.current?.state, .finished)
    XCTAssertTrue(reopened.store.data.notes.first?.text.contains("核对数量") == true)
  }
  func testInterruptedAfterSideEffectsDoesNotDuplicateObjects() async throws {
    let m = try fresh()
    let h = m.goals
    h.plan("整理需求，确认排期")
    h.launch()
    await h.tick()
    let job = try XCTUnwrap(h.current)
    h.decide(job.id, stepID: job.current!.id, lines: "整理需求\n确认排期")
    let before = try VaultRecord(h.index).read()
    await h.tick()
    XCTAssertEqual(m.planner.book.plans.count, 2)
    try VaultRecord(h.index).write(before)
    let resumed = GoalCenter(m)
    await resumed.tick()
    XCTAssertEqual(m.planner.book.plans.count, 2)
    for t in m.planner.book.plans { m.planner.toggle(t.id) }
    await resumed.tick()
    await resumed.tick()
    resumed.decide(job.id, stepID: resumed.current!.current!.id)
    let checkpoint = try VaultRecord(h.index).read()
    let n = m.store.data.notes.count
    await resumed.tick()
    try VaultRecord(h.index).write(checkpoint)
    let final = GoalCenter(m)
    await final.tick()
    XCTAssertEqual(final.current?.state, .finished)
    XCTAssertEqual(m.store.data.notes.count, n + 1)
  }
  func testMeetingAfterRestartRequiresReviewAndDoesNotRunInput() async throws {
    let m = try fresh()
    let h = m.goals
    h.plan("会议纪要跟进")
    h.launch()
    await h.tick()
    let id = h.current!.id
    await h.attach(id, items: [.init(.text("- [ ] 核对配置\n- [x] 已办\nTODO: 执行脚本\n1. 核对配置"), "测试")])
    await h.tick()
    await h.tick()
    let resumed = GoalCenter(m)
    XCTAssertEqual(resumed.actionLines, "核对配置\n执行脚本")
    XCTAssertTrue(m.planner.book.plans.isEmpty)
    resumed.decide(id, stepID: resumed.current!.current!.id, lines: "核对配置")
    await resumed.tick()
    await resumed.tick()
    XCTAssertEqual(m.planner.book.plans.map(\.title), ["核对配置"])
    XCTAssertFalse(m.commands.isRunning)
    m.planner.delete(m.planner.book.plans[0].id)
    await resumed.tick()
    XCTAssertEqual(resumed.current?.state, .blocked)
    resumed.finishTracking(id)
    XCTAssertEqual(resumed.current?.current?.op, .review)
    XCTAssertTrue(resumed.current!.summary.contains("人工结束"))
  }
  func testFileChangeRequiresExplicitReplacement() async throws {
    let m = try fresh()
    let h = m.goals
    let url = m.dataDirectory.appendingPathComponent("test.txt")
    try Data("B\nA\nB".utf8).write(to: url)
    try m.handoff.insert(HandoffItem.files([url], source: "test"))
    h.plan("整理资源清单")
    h.bindTray()
    try Data("B\nA\nB\nC".utf8).write(to: url, options: .atomic)
    h.launch()
    XCTAssertTrue(h.jobs.isEmpty)
    h.bindTray()
    h.launch()
    try Data("Z\nA\nZ".utf8).write(to: url, options: .atomic)
    await h.tick()
    XCTAssertEqual(h.current?.state, .blocked)
    h.change(h.current!.id, to: .running)
    await h.tick()
    XCTAssertEqual(h.current?.state, .input)
    await h.attach(h.current!.id, items: m.handoff.selection)
    await h.tick()
    XCTAssertEqual(h.current?.steps[0].output, "A\nZ")
  }
  func testPausedTimerAndWorkspaceIsolation() async throws {
    let m = try fresh()
    let h = m.goals
    var t = GoalStep(.timer)
    t.minutes = 5
    let first = h.space
    let job = GoalJob(workspace: first, title: "定时", steps: [t, GoalStep(.review)])
    let now = Date()
    XCTAssertTrue(h.write(job))
    await h.tick(now: now)
    h.change(job.id, to: .paused)
    let hub = GoalCenter(m)
    let future = now.addingTimeInterval(601)
    await hub.tick(now: future)
    XCTAssertEqual(hub.current?.state, .paused)
    hub.change(job.id, to: .running)
    let other = Workspace(name: "另一空间")
    m.store.update {
      $0.workspaces.append(other)
      $0.activeWorkspaceID = other.id
    }
    await hub.tick(now: future)
    XCTAssertTrue(hub.jobs.isEmpty)
    m.store.update { $0.activeWorkspaceID = first }
    XCTAssertEqual(hub.current?.cursor, 0)
    await hub.tick(now: future)
    await hub.tick(now: future)
    XCTAssertEqual(hub.current?.state, .decision)
    hub.snooze(job.id, now: future)
    XCTAssertEqual(GoalCenter(m).current?.snooze, future.addingTimeInterval(600))
    hub.change(job.id, to: .cancelled)
    await hub.tick()
    XCTAssertEqual(hub.current?.state, .cancelled)
    hub.remove(job.id)
    XCTAssertTrue(GoalCenter(m).jobs.isEmpty)
  }
  func testExternalAttemptNeverBlindlyReplayed() async throws {
    let m = try fresh()
    let h = m.goals
    var external = GoalStep(.device)
    external.attempted = true
    let job = GoalJob(workspace: h.space, title: "跨设备", steps: [external, GoalStep(.review)])
    XCTAssertTrue(h.write(job))
    let restored = GoalCenter(m)
    await restored.tick()
    XCTAssertEqual(restored.current?.state, .decision)
    XCTAssertNil(m.handoff.draft)
    XCTAssertTrue(restored.current!.detail.contains("不会自动重试"))
    restored.decide(job.id, stepID: external.id)
    await restored.tick()
    XCTAssertEqual(restored.current?.current?.op, .review)
    XCTAssertNil(m.handoff.draft)
  }
  func testExternalDraftRoundTripAndStaleApproval() async throws {
    let m = try fresh()
    let h = m.goals
    var sent = GoalStep(.textEdit)
    sent.output = "原文"
    let revision = GoalStep(.revision)
    var job = GoalJob(workspace: h.space, title: "复核", steps: [sent, revision, GoalStep(.note)])
    job.cursor = 1
    let url = try XCTUnwrap(h.draftURL(job))
    try FileManager.default.createDirectory(at: h.folder(job.id), withIntermediateDirectories: true)
    try Data(sent.output.utf8).write(to: url)
    XCTAssertTrue(h.write(job))
    await h.tick()
    XCTAssertEqual(h.current?.state, .tracking)
    try Data("第一稿".utf8).write(to: url, options: .atomic)
    let resumed = GoalCenter(m)
    await resumed.tick()
    XCTAssertEqual(resumed.current?.state, .decision)
    try Data("第二稿".utf8).write(to: url, options: .atomic)
    resumed.decide(job.id, stepID: revision.id)
    XCTAssertEqual(resumed.current?.current?.output, "第二稿")
    XCTAssertEqual(resumed.current?.state, .decision)
    resumed.decide(job.id, stepID: revision.id)
    await resumed.tick()
    XCTAssertEqual(m.store.data.notes.first?.text, "第二稿")
  }
  func testRecipeUsesOnlyProcessingAndNoOriginalDestination() async throws {
    let m = try fresh()
    let h = m.goals
    let flow = HandoffFlow(
      name: "清单工作流", steps: [.init(op: .text, rule: .sort)], destination: .device)
    try m.handoff.save(flow)
    h.plan("运行工作流「清单工作流」")
    h.launch()
    await h.tick()
    await h.attach(h.current!.id, items: [.init(.text("B\nA"), "test")])
    await h.tick()
    XCTAssertEqual(h.current?.steps.first?.output, "A\nB")
    XCTAssertNil(m.handoff.draft)
    XCTAssertNil(m.devices.composerDeviceID)
  }
  func testQueueRunsPastPausedAndWaitingGoals() async throws {
    let m = try fresh()
    let h = m.goals
    for i in 0..<3 {
      h.plan("会议记录 \(i)")
      h.launch()
    }
    let id = try XCTUnwrap(h.current?.id)
    h.change(id, to: .paused)
    await h.tick()
    XCTAssertEqual(h.jobs.filter { $0.state == .input }.count, 2)
    XCTAssertEqual(h.current?.state, .paused)
    XCTAssertEqual(
      m.activities.items.filter {
        if case .goal = $0.id { return true }
        return false
      }.count, 3)
  }
  func testConvertingAssistantTasksCreatesNoWorkUntilConfirmed() async throws {
    let m = try fresh()
    let h = m.goals
    let c = m.assistant
    c.suggest("添加待办「检查窗口」")
    c.fromModel = true
    h.importPlan(c)
    XCTAssertFalse(c.canRun)
    XCTAssertTrue(c.goalMode)
    XCTAssertTrue(m.planner.book.plans.isEmpty)
    h.launch()
    await h.tick()
    XCTAssertEqual(h.actionLines, "检查窗口")
    XCTAssertEqual(h.current?.state, .decision)
  }
  func testBadArchiveAndDangerousGoal() throws {
    let m = try fresh()
    let h = m.goals
    h.plan("帮我执行删除文件的脚本")
    XCTAssertNil(h.draft)
    try FileManager.default.createDirectory(at: h.root, withIntermediateDirectories: true)
    let invalid = Data("unreadable".utf8)
    try VaultRecord(h.index).write(invalid)
    let protected = GoalCenter(m)
    protected.plan("整理会议")
    protected.launch()
    XCTAssertTrue(protected.jobs.isEmpty)
    XCTAssertEqual(try VaultRecord(h.index).read(), invalid)
  }
  func testExistingTodoReopenedDuringReviewReturnsToTracking() async throws {
    let m = try fresh()
    let h = m.goals
    let todo = PlanItem(title: "核对资源")
    m.planner.save(todo)
    h.plan("持续跟进待办「核对资源」")
    h.launch()
    await h.tick()
    let id = try XCTUnwrap(h.current?.id)
    XCTAssertEqual(h.current?.state, .tracking)
    m.planner.toggle(todo.id)
    await h.tick()
    await h.tick()
    let review = try XCTUnwrap(h.current?.current)
    XCTAssertEqual(review.op, .review)
    m.planner.toggle(todo.id)
    h.decide(id, stepID: review.id)
    await h.tick()
    XCTAssertEqual(h.current?.state, .tracking)
    XCTAssertEqual(m.planner.book.plans.count, 1)
  }
  func testRevisionRejectsLinkOutsideJob() async throws {
    let m = try fresh()
    let h = m.goals
    let sent = GoalStep(.textEdit)
    var job = GoalJob(
      workspace: h.space, title: "核对", steps: [sent, GoalStep(.revision), GoalStep(.note)])
    job.cursor = 1
    let path = try XCTUnwrap(h.draftURL(job))
    try FileManager.default.createDirectory(at: h.folder(job.id), withIntermediateDirectories: true)
    let outside = m.dataDirectory.appendingPathComponent("outside.txt")
    try Data("other".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
    XCTAssertTrue(h.write(job))
    await h.tick()
    XCTAssertEqual(h.current?.state, .blocked)
    XCTAssertFalse(h.current!.summary.contains("other"))
  }
  func testBindingTwoKindsAndRestartRunsOnlyRemainingStep() async throws {
    let m = try fresh()
    let h = m.goals
    let ctx = try ToolImage.bitmap(5, 5)
    let image = try ToolImage.finish(ctx, name: "test")
    let url = m.dataDirectory.appendingPathComponent("picture.png")
    try image.encoded().write(to: url)
    let files = try HandoffItem.files([url, url], source: "test")
    try m.handoff.insert(files + [.init(.text("a"), "x"), .init(.text("b"), "y")])
    h.plan("版本验收")
    h.bindTray()
    XCTAssertEqual(h.draft?.steps.first?.materials.count, 2)
    h.launch()
    await h.tick()
    XCTAssertEqual(h.current?.cursor, 1)
    let checkpoint = h.current?.steps[0].ended
    let restarted = LauncherModel(directory: m.dataDirectory)
    await restarted.goals.tick()
    await restarted.goals.tick()
    XCTAssertEqual(restarted.goals.current?.steps[0].ended, checkpoint)
    XCTAssertEqual(restarted.goals.current?.state, .decision)
    XCTAssertEqual(restarted.goals.current?.cursor, 2)
  }
}
