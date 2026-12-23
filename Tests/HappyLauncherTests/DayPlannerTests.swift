import AVFoundation
import AppKit
import XCTest
@testable import HappyLauncher

@MainActor
final class DayPlannerTests: XCTestCase {
    private func model() throws -> LauncherModel {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Day-\(UUID())")
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:url) }
        return LauncherModel(directory:url)
    }
    private func wait(_ desk:WorkDesk) async throws {
        for _ in 0..<250 where desk.busy { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(desk.busy)
    }
    func testSnoozeDismissCompleteReopenAndProject() throws {
        let m = try model(), p = m.planner, now = Date()
        let task = PlanItem(title:"验收",alert:now.addingTimeInterval(120))
        let other = PlanItem(title:"review",project:"abc")
        XCTAssertTrue(p.save(task)); XCTAssertTrue(p.save(other))
        p.tick(now); XCTAssertTrue(p.due.isEmpty)
        p.projectOpened("other",now:now); XCTAssertTrue(p.due.isEmpty)
        p.projectOpened("abc",now:now); XCTAssertEqual(p.due.map(\.id),[other.id])
        p.respond(other.id,minutes:10,now:now)
        p.projectOpened("abc",now:now); XCTAssertTrue(p.due.isEmpty)
        p.tick(now.addingTimeInterval(119)); XCTAssertTrue(p.due.isEmpty)
        p.tick(now.addingTimeInterval(120)); XCTAssertEqual(p.due.map(\.id),[task.id])
        p.respond(task.id,now:now)
        let reopened = DayPlanner(m)
        reopened.tick(now.addingTimeInterval(600)); XCTAssertEqual(reopened.due.map(\.id),[other.id])
        reopened.toggle(other.id); XCTAssertTrue(reopened.due.isEmpty)
        XCTAssertTrue(reopened.item(other.id)!.done)
    }
    func testFocusPauseExtendReopenQuietAlertsAndNoRepeat() throws {
        let m = try model(), p = m.planner, now = Date()
        let normal = PlanItem(title:"普通",alert:now)
        let urgent = PlanItem(title:"重要",priority:true,alert:now)
        let event = PlanItem(title:"会议",event:true,due:now,alert:now)
        for value in [normal,urgent,event] { XCTAssertTrue(p.save(value)) }
        p.beginFocus(minutes:1,itemID:normal.id,now:now)
        XCTAssertEqual(Set(p.due.map(\.id)),Set([urgent.id,event.id]))
        p.pause(now.addingTimeInterval(20)); XCTAssertEqual(p.due.count,3)
        let restored = DayPlanner(m)
        XCTAssertEqual(restored.book.focus?.remaining(now.addingTimeInterval(600)),40)
        restored.extend(now.addingTimeInterval(21)); XCTAssertEqual(restored.book.focus?.paused,340)
        restored.pause(now.addingTimeInterval(60))
        XCTAssertEqual(restored.book.focus?.clock(now.addingTimeInterval(60)),"05:40")
        let resumed = DayPlanner(m)
        resumed.tick(now.addingTimeInterval(900)); resumed.tick(now.addingTimeInterval(902))
        XCTAssertEqual(resumed.book.log.count,1); XCTAssertEqual(resumed.book.log[0].seconds,360)
        XCTAssertEqual(resumed.due.count,3); XCTAssertNil(resumed.book.focus)
        XCTAssertEqual(resumed.book.finished?.itemID,normal.id)
        XCTAssertFalse(resumed.item(normal.id)!.done)
        resumed.beginFocus(minutes:5,rest:true,now:now)
        resumed.tick(now.addingTimeInterval(300)); XCTAssertEqual(resumed.book.log.count,1)
        resumed.beginFocus(minutes:25,now:now)
        resumed.finish(now.addingTimeInterval(20),cancel:true)
        XCTAssertNil(resumed.book.finished); XCTAssertEqual(resumed.book.log.count,1)
    }
    func testRepeatSkipsWeekendsAndMissedOccurrences() throws {
        var cal = Calendar(identifier:.gregorian); cal.timeZone = try XCTUnwrap(TimeZone(identifier:"America/Los_Angeles"))
        let fri = cal.date(from:DateComponents(year:2026,month:3,day:6,hour:9))!
        let task = PlanItem(title:"计划",due:fri,alert:fri.addingTimeInterval(-600),repeatMode:.weekdays)
        let next = try XCTUnwrap(task.successor(after:fri,calendar:cal))
        XCTAssertEqual(cal.component(.day,from:next.due!),9)
        XCTAssertEqual(cal.component(.hour,from:next.due!),9)
        XCTAssertEqual(next.due!.timeIntervalSince(next.alert!),600)
        let m = try model(), p = m.planner
        p.save(task); p.toggle(task.id,now:fri.addingTimeInterval(9*86400))
        XCTAssertEqual(p.book.plans.filter{ !$0.done }.count,1)
        p.toggle(task.id); p.toggle(task.id)
        XCTAssertEqual(p.book.plans.filter{ !$0.done }.count,1)
    }
    func testMonthGridMondayStartIncludingLeapDay() throws {
        let cal = Calendar(identifier:.gregorian)
        let day = cal.date(from:DateComponents(year:2024,month:2,day:29))!
        let grid = MonthView.days(day,cal:cal)
        XCTAssertEqual(grid.count,42); XCTAssertEqual(cal.component(.weekday,from:grid[0]),2)
        XCTAssertTrue(grid.contains(day))
    }
    func testMonitorGeometryAndGrid() throws {
        let left = DeskScreen(id:"A",name:"A",bounds:CGRect(x:-1600,y:-240,width:1600,height:900))
        let main = DeskScreen(id:"B",name:"B",bounds:CGRect(x:0,y:32,width:1280,height:780))
        let frame = CGRect(x:-1600,y:-240,width:800,height:450)
        let stamp = try XCTUnwrap(DeskFrame(frame,screens:[main,left]))
        XCTAssertEqual(stamp.display,"A")
        XCTAssertEqual(stamp.resolved([main,left]),frame)
        XCTAssertEqual(stamp.resolved([main]),CGRect(x:0,y:32,width:640,height:390))
        XCTAssertEqual(DeskScreen.flip(DeskScreen.flip(frame,at:1080),at:1080),frame)
        for tile in Tile.allCases { XCTAssertTrue(left.bounds.contains(tile.frame(in:left.bounds))) }
        let frames = (0..<5).map { Tile.grid.frame(in:main.bounds,index:$0,count:5) }
        for (i,r) in frames.enumerated() {
            XCTAssertTrue(main.bounds.contains(r))
            XCTAssertFalse(frames.dropFirst(i+1).contains { r.intersects($0) })
        }
    }
    func testWindowMatchingCannotGuessByApp() throws {
        let frame = DeskFrame(CGRect(x:0,y:0,width:40,height:50),screens:[.init(id:"A",name:"main",bounds:CGRect(x:0,y:0,width:200,height:200))])!
        func live(_ id:String,_ doc:String?) -> LiveWindow {
            LiveWindow(id:id,pid:getpid(),appBundleID:"fixture",appName:"Editor",title:"Readme",document:doc,element:AXUIElementCreateApplication(getpid()))
        }
        let a = live("a","/a"), b = live("b","/b")
        var saved = WindowStamp(id:"old",bundle:"fixture",name:"Editor",title:"Readme",document:nil,frame:frame)
        XCTAssertNil(saved.match([a,b])); XCTAssertEqual(saved.match([a])?.id,"a")
        saved.document="/b"; XCTAssertEqual(saved.match([a,b])?.id,"b")
        saved.id="a"; XCTAssertNil(saved.match([a]))
        saved.bundle="other"; XCTAssertNil(saved.match([a,b]))
    }
    func testRestoreAppendsAndSkipsChangedFiles() async throws {
        let m = try model(), d = m.desk
        let file = m.dataDirectory.appendingPathComponent("list.txt")
        try Data("one".utf8).write(to:file)
        let image = try ToolImage.finish(ToolImage.bitmap(40,25),name:"a")
        try m.handoff.insert([.init(.image(image),"截图"),.init(.text("note"),"便签"),.init(.file(try FileReference(url:file)),"Finder")])
        d.save(SceneCapture(name:"review",next:"check",materials:true,remind:true))
        try await wait(d)
        let reopened = WorkDesk(m)
        let scene = try XCTUnwrap(reopened.scenes.first)
        XCTAssertEqual(scene.materials.count,3)
        XCTAssertEqual(m.planner.book.plans.first?.scene,scene.id.uuidString)
        m.handoff.clear()
        try m.handoff.insert([.init(.text("existing"),"old")])
        try Data("changed data".utf8).write(to:file)
        reopened.restore(scene,layout:false,materials:true,notes:false,workspace:false,comparison:false)
        try await wait(reopened)
        XCTAssertEqual(m.handoff.items.count,3); XCTAssertEqual(m.handoff.selection.count,2)
        XCTAssertEqual(try m.handoff.selection[0].image().height,25)
        XCTAssertEqual(m.handoff.items[0].label,"existing")
        XCTAssertFalse(m.commands.isRunning); XCTAssertFalse(m.dictation.active)
        XCTAssertNil(m.devices.composerDeviceID); XCTAssertNil(m.planner.book.focus)
        reopened.remove(scene)
        XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:reopened.folder(scene.id).path))
        XCTAssertNil(m.planner.book.plans.first?.scene)
    }
    func testDefaultSnapshotDoesNotPersistTemporaryContents() async throws {
        let m = try model()
        try m.handoff.insert([.init(.text("test-private-value"),"text")])
        m.desk.save(SceneCapture(name:"demo"))
        try await wait(m.desk)
        XCTAssertTrue(m.desk.scenes[0].materials.isEmpty)
        XCTAssertFalse(try String(decoding: VaultRecord(m.desk.index).read(), as: UTF8.self).contains("test-private-value"))
    }
    func testJournalWithSilentFixtureAndDelete() throws {
        let m = try model(), p = m.planner
        let value = VoiceEntry(title:"Fixture",text:"test",audio:true)
        let file = p.voice.audioURL(value.id)
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        do {
            let output = try AVAudioFile(forWriting:file,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1])
            let buffer = AVAudioPCMBuffer(pcmFormat:output.processingFormat,frameCapacity:44100)!
            buffer.frameLength = 44100
            memset(buffer.floatChannelData![0],0,44100*4)
            try output.write(from:buffer)
        }
        XCTAssertGreaterThan(try AVAudioPlayer(contentsOf:file).duration,0.9)
        try VaultRecord(file).write(Data(contentsOf: file))
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(p.change { $0.voices.append(value) })
        p.save(PlanItem(title:"linked",voice:value.id.uuidString))
        let reloaded = DayPlanner(m)
        XCTAssertEqual(reloaded.book.voices.first,value)
        reloaded.voice.remove(value)
        XCTAssertNil(reloaded.book.plans.first?.voice)
        XCTAssertFalse(VaultRecord(file).exists())
    }
    func testTranscriptionRequiresCallAndAppendsWithoutLosingText() async throws {
        let m = try model(), journal = m.planner.voice
        let item = VoiceEntry(title:"Sample",text:"原记录",audio:true)
        let url = journal.audioURL(item.id)
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try VaultRecord(url).write(Data([0,1,2]))
        XCTAssertTrue(m.planner.change { $0.voices.append(item) })
        XCTAssertNil(journal.transcribing)
        journal.transcribe(item) { bytes in
            guard bytes == Data([0,1,2]) else { throw WorkspaceError.message("invalid fixture") }
            return "转写样例"
        }
        for _ in 0..<100 where journal.transcribing != nil { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(m.planner.book.voices.first?.text,"原记录\n转写样例")
        XCTAssertTrue(VaultRecord(url).exists())
    }
    func testUnreadableStoresStayProtected() async throws {
        let m = try model()
        let bad = Data("invalid".utf8)
        let url = m.dataDirectory.appendingPathComponent("day-planner.json")
        try VaultRecord(url).write(bad)
        let p = DayPlanner(m)
        XCTAssertFalse(p.save(PlanItem(title:"no")))
        XCTAssertEqual(try VaultRecord(url).read(),bad)
        try VaultRecord(m.desk.index).write(bad)
        let d = WorkDesk(m)
        XCTAssertThrowsError(try d.write([]))
        XCTAssertEqual(try VaultRecord(d.index).read(),bad)
    }
}
