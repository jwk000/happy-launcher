import AppKit
import XCTest

@testable import HappyLauncher

@MainActor
final class MindTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "memory-test-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return LauncherModel(directory: root)
  }
  func testRememberRecallPreferenceRestartAndForget() async throws {
    let m = try fresh()
    let c = m.assistant
    c.suggest("记住我的验收顺序是先配置后截图")
    XCTAssertTrue(m.memory.profile.facts.isEmpty)
    await c.execute()
    let fact = try XCTUnwrap(m.memory.profile.facts.first)
    try m.memory.remember("先截图后配置", id: fact.id)
    c.suggest("记住我每轮专注三十五分钟")
    await c.execute()
    c.suggest("开始专注")
    XCTAssertEqual(c.steps.first?.minutes, 35)
    c.suggest("开始专注一小时")
    XCTAssertEqual(c.steps.first?.minutes, 60)
    c.suggest("查找记忆 截图")
    await c.execute()
    XCTAssertTrue(c.result.contains("先截图后配置"))
    let read = LeMemory(m)
    XCTAssertEqual(read.profile.preferred, 35)
    XCTAssertEqual(read.profile.facts.map(\.text), ["先截图后配置"])
    m.memory.clear()
    XCTAssertTrue(LeMemory(m).profile.facts.isEmpty)
    XCTAssertNil(LeMemory(m).profile.preferred)
  }
  func testWorkspaceSeparationAndStalePreviews() async throws {
    let m = try fresh()
    try m.memory.remember("A 的记录")
    let old = m.memory.space
    m.assistant.suggest("记住新的事项")
    let another = Workspace(name: "B")
    m.store.update {
      $0.workspaces.append(another)
      $0.activeWorkspaceID = another.id
    }
    XCTAssertNotEqual(m.memory.space, old)
    await m.assistant.execute()
    XCTAssertTrue(m.memory.profile.facts.isEmpty)
    try m.memory.remember("B 的记录")
    m.store.update { $0.activeWorkspaceID = old }
    XCTAssertEqual(m.memory.profile.facts.map(\.text), ["A 的记录"])
  }
  func testThreeRunsPromoteWithNoStoredMaterial() async throws {
    let m = try fresh()
    let c = m.assistant
    for n in 1...3 {
      m.handoff.clear()
      try m.handoff.insert([.init(.text("私密文本\(n)\n私密文本\(n)"), "私密来源")])
      c.suggest("接力盘里的文字去重、自然排序、加行号，打开文本工具")
      await c.execute()
      XCTAssertTrue(c.feedback.isEmpty, c.feedback)
      XCTAssertEqual(m.memory.hints().count, n == 3 ? 1 : 0)
    }
    let raw = try String(decoding: VaultRecord(m.memory.url).read(), as: UTF8.self)
    XCTAssertFalse(raw.contains("私密"))
    let loaded = LeMemory(m)
    let hint = try XCTUnwrap(loaded.hints().first)
    c.preview(hint)
    XCTAssertEqual(c.steps.first?.verb, .template)
    XCTAssertNotEqual(c.steps.first?.flow?.id, loaded.profile.habits.first?.flow?.id)
    XCTAssertTrue(m.handoff.saved.isEmpty)
    await c.execute()
    XCTAssertEqual(m.handoff.saved.count, 1)
    c.preview(try XCTUnwrap(m.memory.hints().first))
    XCTAssertEqual(c.steps.first?.verb, .flow)
    await c.execute()
    XCTAssertEqual(m.handoff.saved.count, 1)
    XCTAssertEqual(m.memory.profile.habits.count, 1)
    XCTAssertEqual(m.memory.profile.sampleCount, 4)
  }
  func testSuccessfulContinuationOnly() async throws {
    let m = try fresh()
    let a = HandoffFlow(name: "用户命名", steps: [.init(op: .text, rule: .trim)])
    let b = HandoffFlow(steps: [.init(op: .text, rule: .unique)], destination: .text)
    for _ in 0..<3 {
      m.handoff.clear()
      try m.handoff.insert([.init(.text(" a\n a "), "test")])
      let one = await m.handoff.startRun(a)?.value
      let two = await m.handoff.startRun(b)?.value
      XCTAssertEqual(one, true)
      XCTAssertEqual(two, true)
    }
    let hints = m.memory.hints()
    XCTAssertEqual(hints.count, 1)
    guard case .create(let flow) = hints.first?.action else { return XCTFail("missing recipe") }
    XCTAssertEqual(flow.steps.map(\.rule), [.trim, .unique])
    XCTAssertEqual(flow.destination, .text)
    let count = m.memory.profile.sampleCount
    _ = await m.handoff.startRun(a, preview: true)?.value
    _ = await m.handoff.startRun(.init(steps: [.init(op: .ocr)]))?.value
    XCTAssertEqual(m.memory.profile.sampleCount, count)
    XCTAssertFalse(try String(decoding: VaultRecord(m.memory.url).read(), as: UTF8.self).contains("用户命名"))
  }
  func testNoLeakingSubstitutionsAndPausing() throws {
    let m = try fresh()
    let memory = m.memory
    memory.record(.recipe, flow: .init(steps: [.init(op: .text, rule: .regex, pattern: "私密")]))
    memory.record(.recipe, flow: .init(steps: [.init(op: .names)], destination: .device))
    XCTAssertTrue(memory.profile.habits.isEmpty)
    memory.update { $0.learning = false }
    memory.record(.focus, minutes: 45)
    XCTAssertTrue(memory.profile.habits.isEmpty)
    memory.update { $0.learning = true }
    let now = Date()
    for _ in 1...3 { memory.record(.focus, minutes: 45, now: now) }
    XCTAssertEqual(memory.focusLength(now), 45)
    m.planner.save(PlanItem(title: "测试"))
    let hint = try XCTUnwrap(memory.hints(now).first)
    memory.hide(hint.id, until: now.addingTimeInterval(120))
    XCTAssertTrue(memory.hints(now).isEmpty)
    XCTAssertEqual(LeMemory(m).hints(now.addingTimeInterval(130)).count, 1)
    memory.update { $0.proactive = false }
    XCTAssertTrue(memory.hints(now.addingTimeInterval(130)).isEmpty)
    memory.forget(hint.id)
    XCTAssertEqual(memory.focusLength(now), 25)
  }
  func testRetentionCorruptFileProtected() throws {
    let m = try fresh()
    let memory = m.memory
    memory.record(.recap, now: Date().addingTimeInterval(-91 * 86400))
    XCTAssertEqual(LeMemory(m).profile.sampleCount, 0)
    let damaged = Data("bad data".utf8)
    try VaultRecord(memory.url).write(damaged)
    let safe = LeMemory(m)
    XCTAssertTrue(safe.protected)
    safe.record(.focus, minutes: 25)
    XCTAssertThrowsError(try safe.remember("测试"))
    XCTAssertEqual(try VaultRecord(memory.url).read(), damaged)
  }
  func testAgendaPriorityBufferAndMeetingProtection() async throws {
    let m = try fresh()
    let now = Date()
    let important = PlanItem(title: "重要", priority: true)
    m.planner.save(important)
    m.planner.save(PlanItem(title: "普通"))
    m.planner.save(PlanItem(title: "明天", due: now.addingTimeInterval(86400)))
    let meeting = PlanItem(title: "会议", event: true, due: now, minutes: 10)
    m.planner.save(meeting)
    m.memory.update { $0.preferred = 35 }
    let c = m.assistant
    c.suggest("规划接下来两小时")
    XCTAssertEqual(c.steps.count, 2, c.feedback)
    XCTAssertEqual(c.steps.first?.scheduledTask, important.id)
    let start = try XCTUnwrap(c.steps.first?.when)
    XCTAssertEqual(start, now.addingTimeInterval(600))
    XCTAssertEqual(c.steps.last?.when, start.addingTimeInterval(2400))
    let collision = PlanItem(title: "新增日程", event: true, due: start, minutes: 15)
    m.planner.save(collision)
    await c.execute()
    XCTAssertTrue(c.feedback.contains("冲突"))
    XCTAssertEqual(m.planner.book.plans.count, 5)
    m.planner.delete(collision.id)
    c.suggest("规划接下来两小时")
    await c.execute()
    XCTAssertTrue(c.feedback.isEmpty, c.feedback)
    XCTAssertEqual(m.planner.item(important.id), important)
    XCTAssertEqual(m.planner.book.plans.filter { $0.scheduledTask != nil }.count, 2)
    XCTAssertTrue(LeAgenda.pending(m.planner, now: Date()).isEmpty)
  }
  func testAgendaRejectsChangedTask() async throws {
    let m = try fresh()
    let task = PlanItem(title: "原始")
    m.planner.save(task)
    m.assistant.suggest("规划今天")
    if m.assistant.steps.isEmpty { m.assistant.suggest("规划接下来两小时") }
    m.planner.toggle(task.id)
    await m.assistant.execute()
    XCTAssertEqual(m.planner.book.plans.count, 1)
    XCTAssertTrue(m.assistant.feedback.contains("待办"))
  }

  func testCloudContextRequiresExplicitSelection() throws {
    let m = try fresh()
    let c = m.assistant
    XCTAssertTrue(m.memory.setModel("test-model"))
    try m.memory.remember("私密手记")
    m.planner.save(PlanItem(title: "私密标题", memo: "绝不发送"))
    c.prompt = "帮我制定计划"
    let local = LeCloudRequest(c, facts: false, tasks: false)
    let req = try local.build(key: "fake-credential")
    let body = try XCTUnwrap(req.httpBody)
    let raw = String(decoding: body, as: UTF8.self)
    XCTAssertEqual(req.url?.host, "api.openai.com")
    XCTAssertFalse(raw.contains("私密"))
    XCTAssertFalse(raw.contains("fake-credential"))
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(json["store"] as? Bool, false)
    let included = LeCloudRequest(c, facts: true, tasks: true)
    XCTAssertTrue(included.input.contains("私密手记"))
    XCTAssertTrue(included.input.contains("私密标题"))
    XCTAssertFalse(included.input.contains("绝不发送"))
  }
  func response(action: String = "task", minutes: Int = 0) throws -> Data {
    let step: [String: Any] = [
      "title": "验收入口", "action": action, "minutes": minutes, "important": true, "start": "",
      "destination": "", "operations": [],
    ]
    let draft = try JSONSerialization.data(
      withJSONObject: ["summary": "先验收入口", "steps": [step]] as [String: Any])
    return try JSONSerialization.data(
      withJSONObject: [
        "status": "completed",
        "output": [
          [
            "type": "message",
            "content": [["type": "output_text", "text": String(decoding: draft, as: UTF8.self)]],
          ] as [String: Any]
        ],
      ] as [String: Any])
  }
  func testCloudPlanNeverExecutesWithoutConfirmation() async throws {
    let m = try fresh()
    let c = m.assistant
    _ = m.memory.setModel("test-model")
    c.prompt = "计划"
    let fixture = try response()
    c.ask(LeCloudRequest(c, facts: false, tasks: false)) { _ in fixture }
    await c.planning?.value
    XCTAssertTrue(c.fromModel)
    XCTAssertTrue(m.planner.book.plans.isEmpty)
    XCTAssertEqual(c.steps.first?.title, "验收入口")
    await c.execute()
    XCTAssertEqual(m.planner.book.plans.first?.title, "验收入口")
  }
  func testCloudRejectsUnsafeIncompleteOrStale() async throws {
    XCTAssertThrowsError(try LeCloud.decode(response(action: "shell")))
    XCTAssertThrowsError(try LeCloud.decode(response(action: "focus", minutes: 99999)))
    XCTAssertThrowsError(try LeCloud.decode(Data(#"{"status":"incomplete","output":[]}"#.utf8)))
    let m = try fresh()
    let c = m.assistant
    _ = m.memory.setModel("test-model")
    c.prompt = "规划"
    let old = LeCloudRequest(c, facts: true, tasks: false)
    try m.memory.remember("新偏好")
    c.ask(old) { _ in
      XCTFail("should not send")
      return Data()
    }
    XCTAssertFalse(c.busy)
    XCTAssertFalse(c.canRun)
    let fixture = try response()
    c.ask(LeCloudRequest(c, facts: false, tasks: false)) { _ in fixture }
    c.cancel()
    await c.planning?.value
    XCTAssertFalse(c.canRun)
    XCTAssertTrue(c.feedback.contains("停止"))
  }
  func testProjectRequiresThreeDistinctDaysAndMatchingHour() throws {
    let m = try fresh()
    let entry = ProjectEntry(title: "验收入口")
    m.store.update { $0.projects = [entry] }
    let now = Date()
    let previous = now.addingTimeInterval(-86400)
    for _ in 0..<3 { m.planner.projectOpened(entry.id, now: previous) }
    XCTAssertTrue(m.memory.hints(now).isEmpty)
    for n in [2, 3] {
      m.planner.projectOpened(entry.id, now: now.addingTimeInterval(-Double(n) * 86400))
    }
    XCTAssertTrue(m.memory.hints(now.addingTimeInterval(4 * 3600)).isEmpty)
    let suggestion = try XCTUnwrap(m.memory.hints(now).first)
    m.assistant.preview(suggestion)
    XCTAssertEqual(m.assistant.steps.first?.verb, .project)
    XCTAssertEqual(m.assistant.steps.first?.target, entry.id)
    m.planner.projectOpened(entry.id, now: now)
    XCTAssertTrue(m.memory.hints(now).isEmpty)
    XCTAssertFalse(try String(decoding: VaultRecord(m.memory.url).read(), as: UTF8.self).contains(entry.title))
  }
  func testTextToolsRealContinuationAndNoReplacement() async throws {
    let m = try fresh()
    let tools = m.textTools
    for n in 1...3 {
      tools.receive(" sample \(n)\n sample \(n) ")
      tools.rule = TextRule(operation: .trim)
      tools.apply()
      while tools.processing { try await Task.sleep(for: .milliseconds(1)) }
      tools.continueProcessing()
      tools.rule = TextRule(operation: .unique)
      tools.apply()
      while tools.processing { try await Task.sleep(for: .milliseconds(1)) }
    }
    let first = try XCTUnwrap(m.memory.hints().first)
    guard case .create(let recipe) = first.action else { return XCTFail() }
    XCTAssertEqual(recipe.steps.map(\.rule), [.trim, .unique])
    XCTAssertFalse(try String(decoding: VaultRecord(m.memory.url).read(), as: UTF8.self).contains("sample "))
  }
  func testCloudWorkflowValidatesTypedOperations() throws {
    func plan(_ ops: [String]) throws -> Data {
      let step: [String: Any] = [
        "action": "workflow", "operations": ops, "destination": "note", "title": "截图摘要",
        "minutes": 0, "important": false, "start": "",
      ]
      let draft = try JSONSerialization.data(
        withJSONObject: ["summary": "生成模板", "steps": [step]] as [String: Any])
      let result: [String: Any] = [
        "type": "message",
        "content": [["type": "output_text", "text": String(decoding: draft, as: UTF8.self)]],
      ]
      return try JSONSerialization.data(
        withJSONObject: ["status": "completed", "output": [result]] as [String: Any])
    }
    let (_, actions) = try LeCloud.decode(plan(["ocr", "join", "removeBlank"]))
    XCTAssertEqual(actions.first?.verb, .template)
    XCTAssertEqual(actions.first?.flow?.destination, .note)
    XCTAssertThrowsError(try LeCloud.decode(plan(["ocr", "readUTF8"])))
    XCTAssertThrowsError(try LeCloud.decode(plan(["execute"])))
  }
  func testMemorySurvivesModelRecreation() throws {
    let m = try fresh()
    m.store.update { $0.workspaces[0].name = "验收" }
    XCTAssertTrue(m.store.flush())
    try m.memory.remember("跨重启")
    let other = LauncherModel(directory: m.dataDirectory)
    XCTAssertEqual(other.memory.profile.facts.map(\.text), ["跨重启"])
  }
}
