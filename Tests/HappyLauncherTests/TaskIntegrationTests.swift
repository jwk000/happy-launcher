import AppKit
import XCTest
@testable import HappyLauncher

@MainActor final class TaskIntegrationTests: XCTestCase {
    private func fresh() throws -> LauncherModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = LauncherModel(directory: root)
        XCTAssertTrue(model.store.flush())
        return model
    }

    func testRemindersAndTimerRemainIndependentAndRecurringPlanKeepsItsID() throws {
        let m = try fresh()
        let now = Date()
        let first = PlanItem(title: "日检", priority: true, due: now, alert: now.addingTimeInterval(-2), repeatMode: .daily)
        let second = PlanItem(title: "检查报告", priority: true, alert: now.addingTimeInterval(-1))
        XCTAssertTrue(m.planner.save(first))
        XCTAssertTrue(m.planner.save(second))
        m.planner.beginFocus(minutes: 25, itemID: first.id)
        let focus = try XCTUnwrap(m.planner.book.focus)
        let rows = m.activities.entries()
        XCTAssertEqual(rows.filter(TaskEntry.Filter.waiting.matches).count, 2)
        XCTAssertEqual(rows.filter(TaskEntry.Filter.plan.matches).count, 2)
        XCTAssertTrue(rows.contains { $0.id == .focus(focus.id) })
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(m.activities.items.map(\.id), [.planner])
        m.activities.open(.plan(first.id))
        XCTAssertEqual(m.planner.highlighted, first.id)
        XCTAssertEqual(m.section, .planner)
        m.planner.respond(second.id, minutes: 10)
        m.planner.toggle(first.id)
        let next = m.activities.entries()
        XCTAssertEqual(next.filter(TaskEntry.Filter.finished.matches).map(\.id), [.plan(first.id)])
        XCTAssertEqual(next.filter(TaskEntry.Filter.waiting.matches).count, 0)
        XCTAssertEqual(m.planner.book.plans.filter { $0.repeatMode == .daily && !$0.done }.count, 1)
        XCTAssertEqual(m.planner.book.focus?.id, focus.id)
    }

    func testGoalsAreUniqueAndScopedAndCancelledIsNotCompleted() throws {
        let m = try fresh()
        let states: [GoalState] = [.running, .input, .decision, .tracking, .paused, .blocked, .finished, .cancelled]
        for state in states {
            XCTAssertTrue(m.goals.write(.init(workspace: m.goals.space, title: state.rawValue,
                                               steps: [.init(.review, "核对")], state: state)))
        }
        let other = GoalJob(workspace: "other", title: "其他空间", steps: [.init(.review, "核对")])
        XCTAssertTrue(m.goals.write(other))
        let rows = m.activities.entries()
        XCTAssertEqual(rows.count, states.count)
        XCTAssertEqual(Set(rows.map(\.id)).count, states.count)
        XCTAssertEqual(rows.filter(TaskEntry.Filter.waiting.matches).count, 3)
        XCTAssertEqual(rows.filter(TaskEntry.Filter.paused.matches).count, 1)
        XCTAssertEqual(rows.filter(TaskEntry.Filter.finished.matches).map(\.title), ["已完成"])
        XCTAssertEqual(rows.filter(TaskEntry.Filter.cancelled.matches).map(\.title), ["已取消"])
        XCTAssertEqual(states.filter(GoalFilter.active.matches), [.running, .tracking])
        XCTAssertEqual(states.filter(GoalFilter.history.matches), [.finished, .cancelled])
        let pending = try XCTUnwrap(m.goals.jobs.first(where: { $0.state == .decision }))
        m.activities.open(.goal(pending.id))
        XCTAssertEqual(m.section, .assistant)
        XCTAssertEqual(m.assistant.area, .tasks)
        XCTAssertEqual(m.goals.selected, pending.id)
        XCTAssertEqual(m.goals.current?.state, .decision)
        m.activities.open(.goal(other.id))
        XCTAssertEqual(m.goals.selected, pending.id)
        m.goals.change(pending.id, to: .paused)
        let reopened = LauncherModel(directory: m.dataDirectory)
        XCTAssertTrue(reopened.activities.entries().contains { $0.id == .goal(pending.id) && $0.phase == .paused })
    }

    func testNavigationNeverStartsOrReauthorizesIntelligentExecution() throws {
        let m = try fresh()
        let grant = EngineGrant(try XCTUnwrap(EngineTool.core.first))
        try m.engine.start("统计待办", run: EngineRun(grants: [grant]))
        let job = try XCTUnwrap(m.goals.current)
        XCTAssertTrue(m.engine.authorized(job.id))
        m.goals.change(job.id, to: .paused)
        let reopened = LauncherModel(directory: m.dataDirectory)
        for area in AssistantArea.allCases { reopened.assistant.area = area }
        reopened.activities.open(.goal(job.id))
        XCTAssertFalse(reopened.engine.authorized(job.id))
        XCTAssertNil(reopened.engine.busy)
        XCTAssertEqual(reopened.goals.current?.state, .paused)
        XCTAssertEqual(reopened.goals.current?.engine?.calls, 0)
        XCTAssertEqual(reopened.goals.current?.engine?.grants.first?.id, grant.id)
    }

    func testReviewAndTransferLinksLeavePendingDataUntouched() throws {
        let m = try fresh()
        let pending = SyncPending(peer: "mac", batch: .init(revisions: []))
        let transfer = LANTransferRecord(id: "sending", deviceID: "mac", deviceName: "测试机", outgoing: true, state: .transferring)
        let done = LANTransferRecord(id: "done", deviceID: "mac", deviceName: "测试机", outgoing: true, state: .completed)
        m.store.update {
            $0.syncState = SyncState(profiles: [.init(id: "mac")], pending: [pending])
            $0.transferHistory = [done]
        }
        m.devices.jobs = [transfer.id: transfer, done.id: done]
        m.devices.pairRequests = [.init(id: "pair", name: "设备", fingerprint: "", code: "123456", expires: Date().addingTimeInterval(300))]
        let rows = m.activities.entries()
        XCTAssertEqual(rows.filter(TaskEntry.Filter.background.matches).count, 4)
        XCTAssertEqual(rows.filter(TaskEntry.Filter.finished.matches).map(\.id), [.transferHistory(done.id)])
        XCTAssertFalse(rows.contains { $0.detail.contains("123456") })
        m.activities.open(.review(pending.id))
        XCTAssertEqual(m.devices.page, "配置同步")
        XCTAssertEqual(m.sync.page, "待审核")
        XCTAssertEqual(m.sync.selection, pending.peer)
        XCTAssertEqual(m.sync.state.pending, [pending])
        m.activities.open(.activity(.transfer(transfer.id)))
        XCTAssertEqual(m.devices.page, "传输任务")
        XCTAssertEqual(m.devices.jobs[transfer.id], transfer)
        m.activities.open(.transferHistory(done.id))
        XCTAssertEqual(m.devices.page, "历史记录")
    }

    func testAreasRetainPlanAndLinkToExistingFeature() throws {
        let m = try fresh()
        let assistant = m.assistant
        assistant.suggest("新建待办，核对计划")
        XCTAssertTrue(assistant.hasPlan)
        let steps = assistant.steps.map(\.id)
        m.goals.plan("整理今天的工作，安排任务")
        let draft = try XCTUnwrap(m.goals.draft?.id)
        let interpreter = LeInterpreter(model: m)
        for area in AssistantArea.allCases {
            for alias in area.aliases {
                let hit = m.registry.sidebar.navigation(m.registry.features, query: alias).first?.rows.first
                XCTAssertEqual(hit?.id, .assistant, alias)
                XCTAssertEqual(try interpreter.interpret("打开" + alias).first?.target, "assistant", alias)
                assistant.navigate(to: alias)
                XCTAssertEqual(assistant.area, area)
            }
        }
        XCTAssertEqual(assistant.steps.map(\.id), steps)
        XCTAssertEqual(m.goals.draft?.id, draft)
        XCTAssertTrue(m.activities.entries().contains { $0.id == .planReview && $0.phase == .waiting })
        m.activities.open(.planReview)
        XCTAssertEqual(assistant.area, .ask)
        XCTAssertTrue(m.goals.jobs.isEmpty)
        XCTAssertTrue(m.planner.book.plans.isEmpty)
    }

    func testSkillsWorkflowsPreferencesAndPluginReopenWithoutDataMigration() throws {
        let m = try fresh()
        let skill = try m.skills.save(SkillCard.templates[0])
        try m.skills.pin(skill.id)
        let flow = HandoffFlow(name: skill.card.name, destination: .note)
        try m.handoff.save(flow)
        let project = try m.knowledge.create("验收工程", guide: "保留本机规范")
        let plugin = EnginePlugin.examples[0]
        try m.engine.library.install(plugin)
        try m.engine.library.enable(plugin.id, true)
        let revision = try XCTUnwrap(m.engine.library.tools.first?.revision)
        XCTAssertTrue(m.memory.update { $0.learning = false; $0.proactive = false })
        m.manage(.handoff, objectID: flow.id)
        XCTAssertEqual(m.handoff.highlightedFlow, flow.id)
        XCTAssertFalse(m.handoff.busy)
        XCTAssertNil(m.handoff.last)
        for area in AssistantArea.allCases { m.assistant.area = area }
        XCTAssertTrue(m.store.flush())
        let next = LauncherModel(directory: m.dataDirectory)
        XCTAssertEqual(next.skills.items.first?.id, skill.id)
        XCTAssertEqual(next.skills.items.first?.pinned, true)
        XCTAssertEqual(next.handoff.saved, [flow])
        XCTAssertEqual(next.knowledge.current?.id, project.id)
        XCTAssertEqual(next.knowledge.current?.guide, project.guide)
        XCTAssertEqual(next.engine.library.tools.first?.revision, revision)
        XCTAssertEqual(next.engine.library.tools.first?.enabled, true)
        XCTAssertFalse(next.memory.profile.learning)
        XCTAssertFalse(next.memory.profile.proactive)
        XCTAssertTrue(next.goals.jobs.isEmpty)
    }
}
