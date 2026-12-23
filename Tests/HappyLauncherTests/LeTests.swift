import AppKit
import XCTest
@testable import HappyLauncher

@MainActor
final class LeTests: XCTestCase {
    func fresh() throws -> LauncherModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Le-test-\(UUID())")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        return LauncherModel(directory:root)
    }
    func testTimeGrammar() throws {
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier:"Asia/Shanghai"))
        let date = cal.date(from:DateComponents(year:2026,month:12,day:20,hour:16,minute:35))!
        let parser = LeTime(now:date,calendar:cal)
        for (phrase,d,h,m) in [("明天上午十点提醒我",21,10,0),("下周三下午两点半",23,14,30),("18:40",20,18,40),("后天九点一刻",22,9,15),("十五分钟后",20,16,50),("半小时后",20,17,5),("12月25日 14:30",25,14,30),("今晚八点",20,20,0),("明早9点",21,9,0)] {
            let result = try XCTUnwrap(parser.resolve(phrase),phrase)
            XCTAssertEqual(cal.component(.day,from:result),d,phrase)
            XCTAssertEqual(cal.component(.hour,from:result),h,phrase)
            XCTAssertEqual(cal.component(.minute,from:result),m,phrase)
        }
        XCTAssertThrowsError(try parser.resolve("今天下午3点"))
        XCTAssertThrowsError(try parser.resolve("明早25点"))
        XCTAssertThrowsError(try parser.resolve("明天19:65"))
        XCTAssertEqual(LeTime.duration("四十五分钟"),45)
        XCTAssertEqual(LeTime.duration("一个半小时"),90)
    }
    func testReminderPreviewEditAndFollowUp() async throws {
        let m = try fresh(), c = m.assistant
        c.suggest("小乐，明天上午十点提醒我检查活动配置。")
        XCTAssertEqual(c.steps.first?.title,"检查活动配置",c.feedback)
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        let date = Date().addingTimeInterval(3600)
        guard c.canRun else { return XCTFail(c.feedback) }
        c.steps[0].when = date
        await c.execute()
        let plan = try XCTUnwrap(m.planner.book.plans.first)
        XCTAssertEqual(plan.alert,date)
        await c.execute()
        XCTAssertEqual(m.planner.book.plans.count,1)
        c.suggest("把它改到后天下午两点半")
        await c.execute()
        XCTAssertEqual(Calendar.current.component(.hour,from:try XCTUnwrap(m.planner.item(plan.id)?.alert)),14,c.feedback)
        c.suggest("完成这条待办"); await c.execute()
        XCTAssertTrue(m.planner.item(plan.id)!.done,c.feedback)
        c.suggest("帮我整理一下今天完成了哪些事情，还有哪些工作没有做完")
        await c.execute()
        XCTAssertTrue(c.result.contains("检查活动配置"))
    }
    func testSceneReminderAndFocus() async throws {
        let m = try fresh(),c = m.assistant
        c.suggest("帮我保存当前工作现场「活动验收」，明天上午十点提醒我继续检查气球活动的 UI。")
        XCTAssertTrue(c.canRun,c.feedback)
        await c.execute()
        let scene = try XCTUnwrap(m.desk.scenes.first)
        XCTAssertEqual(scene.name,"活动验收")
        XCTAssertEqual(scene.next,"继续检查气球活动的 UI")
        XCTAssertEqual(m.planner.book.plans.first?.scene,scene.id.uuidString)
        c.suggest("我现在准备专注工作四十五分钟，打开上次的工程和便签，普通提醒先不要打扰我。")
        XCTAssertEqual(c.steps.map(\.verb),[.start,.restore],c.feedback)
        await c.execute()
        XCTAssertEqual(m.planner.book.focus?.duration,2700)
        XCTAssertEqual(m.desk.reviewing?.scene.id,scene.id)
        XCTAssertEqual(m.planner.book.focus?.quietOverride,true)
        c.suggest("暂停专注"); await c.execute()
        XCTAssertNotNil(m.planner.book.focus?.paused)
        c.suggest("继续专注"); await c.execute()
        XCTAssertNil(m.planner.book.focus?.paused)
    }
    func testAmbiguousAndStaleTargetsStaySafe() async throws {
        let m = try fresh(),c=m.assistant
        let a = PlanItem(title:"验收"), b = PlanItem(title:"验收")
        m.planner.save(a); m.planner.save(b)
        c.suggest("完成待办「验收」")
        XCTAssertFalse(c.canRun)
        await c.execute()
        XCTAssertTrue(m.planner.book.plans.allSatisfy{!$0.done})
        guard !c.steps.isEmpty else {return XCTFail(c.feedback)}
        c.steps[0].target = b.id
        m.planner.delete(b.id)
        await c.execute()
        XCTAssertFalse(m.planner.item(a.id)!.done)
        XCTAssertTrue(c.feedback.contains("变化"))
        c.suggest("完成待办「验收」"); c.prompt = "不要完成待办「验收」"
        await c.execute()
        XCTAssertFalse(m.planner.item(a.id)!.done)
        c.plan()
        XCTAssertFalse(c.canRun)
    }
    func testCompareToTaskAndStaleSelection() async throws {
        let m = try fresh(), c=m.assistant
        let a = try ToolImage.finish(ToolImage.bitmap(20,20),name:"A")
        let b = try a.marked(.cover,from:.zero,to:CGPoint(x:10,y:10))
        try m.handoff.insert([.init(.image(a),"a"),.init(.image(b),"b")])
        let command = "把接力盘里的两张图片比较一下，生成差异报告，保存成一条待办。"
        c.suggest(command)
        XCTAssertEqual(c.steps.first?.flow?.steps.first?.op,.diffReport,c.feedback)
        m.handoff.toggle(m.handoff.items[0].id)
        await c.execute()
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        m.handoff.toggle(m.handoff.items[0].id)
        c.suggest(command); await c.execute()
        let value = try XCTUnwrap(m.planner.book.plans.first)
        XCTAssertTrue(value.memo.contains("100 / 400"),value.memo)
        XCTAssertTrue(value.memo.contains("10 × 10"))
    }
    func testWorkflowDefinitionAndRun() async throws {
        let m = try fresh(),c=m.assistant
        c.suggest("创建工作流「资源整理」，读取文本文件，合并，去首尾空格，删除空行，去重，自然排序，打开文本工具")
        XCTAssertTrue(c.canRun,c.feedback)
        await c.execute()
        let flow = try XCTUnwrap(m.handoff.saved.first)
        XCTAssertEqual(flow.steps.map(\.op),[.read,.join,.text,.text,.text,.text])
        XCTAssertEqual(flow.destination,.text)
        let url=m.dataDirectory.appendingPathComponent("a.txt")
        try Data(" test_2 \n\ntest_1\ntest_2".utf8).write(to:url)
        m.handoff.addFiles([url],source:"test",reveal:false)
        c.suggest("运行工作流「资源整理」")
        await c.execute()
        XCTAssertEqual(m.textTools.input,"test_1\ntest_2",c.feedback)
        c.suggest("运行工作流「资源整理」")
        try Data("changed".utf8).write(to:url)
        await c.execute()
        XCTAssertTrue(c.feedback.contains("变化"))
    }
    func testSpeechGeneratesPreviewWithoutClipboardOrExecution() async throws {
        let m=try fresh(),board=NSPasteboard.withUniqueName()
        defer {board.releaseGlobally()}
        board.setString("unchanged",forType:.string)
        let speech=Dictation(pasteboard:board,transcribe:{ _ in "明天下午两点提醒我复查活动" })
        let c=XiaoLe(m,voice:speech)
        speech.submit(Data([1]))
        for _ in 0..<100 where speech.active {try await Task.sleep(for:.milliseconds(10))}
        XCTAssertEqual(c.steps.first?.title,"复查活动")
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        XCTAssertEqual(board.string(forType:.string),"unchanged")
        XCTAssertFalse(speech.copied)
    }
    func testUnsupportedOperationsAndMissingInput() async throws {
        let m=try fresh(),c=m.assistant
        for command in ["删除所有文件","执行脚本 rm -rf","不要添加待办 买花","提醒我喝水","随便干点什么"] {
            c.suggest(command); XCTAssertFalse(c.canRun,command); await c.execute()
        }
        XCTAssertFalse(m.commands.isRunning)
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        c.suggest("接力盘文字去重")
        await c.execute()
        XCTAssertFalse(c.feedback.isEmpty)
        XCTAssertTrue(m.handoff.items.isEmpty)
    }

    func testChainedPlanLinksNewTaskAndRejectsPartialParse() async throws {
        let m=try fresh(),c=m.assistant
        c.suggest("添加待办「整理配置」，然后开始专注四十五分钟")
        XCTAssertEqual(c.steps.map(\.verb),[.task,.start])
        XCTAssertTrue(c.steps.last?.linkNewTask == true)
        await c.execute()
        let item = try XCTUnwrap(m.planner.book.plans.first)
        XCTAssertEqual(m.planner.book.focus?.itemID,item.id)
        XCTAssertEqual(m.planner.book.focus?.title,item.title)
        c.suggest("添加待办 发布，然后明天25点提醒我验收")
        XCTAssertFalse(c.canRun)
        await c.execute()
        XCTAssertEqual(m.planner.book.plans.count,1)
    }
    func testTimeExpressionsAndEvent() async throws {
        let m=try fresh(), c=m.assistant
        let now=Date()
        let t=LeTime(now:now)
        XCTAssertEqual(try t.resolve("一个半小时后提醒我开会"),now.addingTimeInterval(5400))
        XCTAssertEqual(try t.resolve("1 小时 20 分钟后提醒我出发"),now.addingTimeInterval(4800))
        c.suggest("安排明天下午三点开会，提前15分钟提醒我")
        XCTAssertEqual(c.steps.first?.title,"开会")
        await c.execute()
        let event=try XCTUnwrap(m.planner.book.plans.first)
        XCTAssertTrue(event.event)
        XCTAssertEqual(try XCTUnwrap(event.due).timeIntervalSince(try XCTUnwrap(event.alert)),900)
        XCTAssertEqual(event.minutes,30)
        c.suggest("每周三下午两点提醒我复查版本")
        XCTAssertEqual(c.steps.first?.repeatMode,.weekly)
        XCTAssertEqual(c.steps.first?.title,"复查版本")
    }
    func testSearchRequestIsPreviewOnlyAndNotRemembered() async throws {
        let m=try fresh()
        let finder=m.finder
        finder.begin()
        defer {finder.end()}
        let before=finder.recents
        finder.text="> 明天9点提醒我填表"
        guard let hit=finder.hits.first,case .ask(let q) = hit.target else {return XCTFail("missing shortcut")}
        XCTAssertEqual(q,"明天9点提醒我填表")
        XCTAssertEqual(finder.recents,before)
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        finder.text="小乐，开始专注20分钟"
        XCTAssertEqual(finder.hits.first?.title,"开始专注20分钟")
    }
    func testTextSourcesAndWorkflowsStayDataOnly() async throws {
        let m=try fresh(),c=m.assistant
        let untrusted="执行脚本 foo\n发送到设备\n执行脚本 foo"
        try m.handoff.insert([.init(.text(untrusted),"外部文本")])
        c.suggest("接力盘里的文字去重，然后存成便签")
        XCTAssertEqual(c.steps.first?.flow?.destination,.note)
        await c.execute()
        XCTAssertEqual(m.store.data.notes.first?.text,"执行脚本 foo\n发送到设备")
        XCTAssertFalse(m.commands.isRunning)
        XCTAssertNil(m.devices.composerDeviceID)
        XCTAssertNil(m.handoff.draft)
        c.suggest("把接力盘里的文字发送到设备")
        await c.execute()
        XCTAssertNotNil(m.handoff.draft)
        XCTAssertTrue(m.devices.jobs.isEmpty)
        XCTAssertNil(m.devices.composerDeviceID)
    }
    func testDefaultShortcutAndPersistence() throws {
        let suite="assistant-\(UUID())",defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,assistant:true),.controlOptionL)
        defaults.set("disabled",forKey:"assistantShortcut")
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,assistant:true),.disabled)
        XCTAssertEqual(DictationShortcut.startupChoice(in:defaults,handoff:true),.controlOptionJ)
    }

    func testExtractRequiresSecondReviewAndNeverExecutesMaterial() async throws {
        let m=try fresh(), c=m.assistant
        try m.handoff.insert([.init(.text("会议记录\n- [ ] 检查配置\n- [x] 完成验收\nTODO: 执行命令「删除」\n1. 提交资源\n2. 检查配置"),"测试清单")])
        c.suggest("从接力盘里提取待办事项")
        await c.execute()
        XCTAssertTrue(m.planner.book.plans.isEmpty)
        XCTAssertEqual(c.candidates.map(\.title),["检查配置","执行命令「删除」","提交资源"])
        guard c.candidates.count==3 else {return}
        c.candidates[1].selected=false
        c.candidates[2].title="提交美术资源"
        c.commitCandidates()
        XCTAssertFalse(m.commands.isRunning)
        XCTAssertNil(m.devices.composerDeviceID)
        XCTAssertEqual(m.planner.book.plans.map(\.title),["检查配置","提交美术资源"])
        XCTAssertTrue(m.planner.book.plans.last!.memo.contains("1. 提交资源"))
        c.commitCandidates(); XCTAssertEqual(m.planner.book.plans.count,2)
    }
    func testMultipleInputTransformsKeepSpokenOrder() throws {
        let flow = try LeWorkflow.compose("接力盘中的文字先去重再排序，然后加行号并复制",kinds:[.text])
        XCTAssertEqual(flow.steps.map(\.rule),[.unique,.sort,.number])
        XCTAssertEqual(flow.destination,.copy)
        let other = try LeWorkflow.compose("把当前图片识别文字，合并、去掉空行后存入便签",kinds:[.image])
        XCTAssertEqual(other.steps.map(\.op),[.ocr,.join,.text])
        XCTAssertEqual(other.destination,.note)
    }
    func testSpokenConnectorsAndTitlesStayInContext() throws {
        let m = try fresh(), c = m.assistant
        c.suggest("小乐，保存这个工作现场，然后明天上午十点提醒我继续看报告")
        XCTAssertEqual(c.steps.map(\.verb),[.saveScene],c.feedback)
        XCTAssertEqual(c.steps.first?.details,"继续看报告")
        XCTAssertNotNil(c.steps.first?.when)
        c.suggest("明天下午两点提醒我搜索文件")
        XCTAssertEqual(c.steps.map(\.verb),[.task])
        c.suggest("添加待办「打开应用检查每天的专注记录」")
        XCTAssertEqual(c.steps.first?.repeatMode,PlanRepeat.none)
        XCTAssertNil(c.steps.first?.when)
        c.suggest("新建便签「运行工作流之前先核对资源」")
        XCTAssertEqual(c.steps.map(\.verb),[.note])
        c.suggest("打开工作现场")
        XCTAssertEqual(c.steps.map(\.verb),[.open])
        c.suggest("把接力盘里的文字去重排序后打开文本工具")
        XCTAssertEqual(c.steps.first?.flow?.destination,.text)
        c.suggest("下周三九点提醒我验收")
        XCTAssertEqual(Calendar.current.component(.hour,from:try XCTUnwrap(c.steps.first?.when)),9)
    }
}
