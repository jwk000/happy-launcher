import AppKit
import Combine
import UserNotifications
import EventKit

enum PlanRepeat: String, Codable, CaseIterable { case none = "不重复", daily = "每天", weekdays = "工作日", weekly = "每周" }
struct PlanItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID().uuidString
    var title = ""
    var memo = ""
    var event = false
    var priority = false
    var due: Date?
    var minutes = 30
    var alert: Date?
    var snooze: Date?
    var acknowledged = false
    var completed: Date?
    var repeatMode = PlanRepeat.none
    var scene: String?
    var project: String?
    var voice: String?
    var scheduledTask: String?
    var done: Bool { completed != nil }
    var fire: Date? { done || acknowledged ? nil : snooze ?? alert }
    func successor(after now: Date, calendar: Calendar = .current) -> Self? {
        guard let due, repeatMode != .none else { return nil }
        var next = due
        repeat {
            guard let day = calendar.date(byAdding:.day,value:repeatMode == .weekly ? 7 : 1,to:next),day > next else { return nil }
            next = day
        } while next <= now || (repeatMode == .weekdays && calendar.isDateInWeekend(next))
        var value = self
        value.id = UUID().uuidString; value.due = next
        value.alert = alert.map { next.addingTimeInterval($0.timeIntervalSince(due)) }
        value.snooze = nil; value.completed = nil; value.acknowledged = false
        return value
    }
}

struct FocusBlock: Identifiable, Codable, Equatable {
    var id = UUID()
    let title: String
    let itemID: String?
    let rest: Bool
    var duration: Int
    var end: Date?
    var paused: Int?
    var quietOverride: Bool?
    func remaining(_ now: Date) -> Int { max(0, paused ?? Int(ceil((end ?? now).timeIntervalSince(now)))) }
    func fraction(_ now: Date) -> Double { max(0,min(1,1 - Double(remaining(now))/Double(max(duration,1)))) }
    func clock(_ now: Date) -> String {
        let seconds = remaining(now)
        return String(format:"%02d:%02d",seconds/60,seconds%60)
    }
}
struct FocusEntry: Codable, Identifiable {
    var id = UUID()
    let title: String
    let seconds: Int
    let date: Date
    let itemID: String?
}
struct VoiceEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    var title: String
    var text: String
    var date = Date()
    var seconds: Int = 0
    var audio = false
}
struct DayBook: Codable {
    var plans = [PlanItem]()
    var focus: FocusBlock?
    var finished: FocusBlock?
    var log = [FocusEntry]()
    var voices = [VoiceEntry]()
    var notify = false
    var gentle = true
}
enum DayPage: String, CaseIterable { case today = "今天", calendar = "日历", all = "待办与日程", voice = "语音记录" }
struct LocalEvent: Identifiable {
    var id = UUID()
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
}

@MainActor
final class DayPlanner: ObservableObject {
    unowned let model: LauncherModel
    @Published private(set) var book = DayBook()
    @Published var page = DayPage.today
    @Published var date = Date()
    @Published var editor: PlanItem?
    @Published var notice = ""
    @Published var focusMinutes = 25
    @Published var focusItem: String?
    @Published var highlighted: String?
    @Published private(set) var pulse = 0
    @Published private(set) var due: [PlanItem] = []
    @Published private(set) var events = [LocalEvent]()
    @Published private(set) var showApple = false
    @Published var notificationStatus = ""
    private var calendarStore: EKEventStore?
    private var scheduleTask: Task<Void,Never>?
    private var unreadable = false
    @Published private(set) var promptID: String?
    private var shown = Set<String>()
    private var promptUntil = Date.distantPast
    private var promptKey: String?
    private var lastDay = Date()
    private var started = false
    private var clock: AnyCancellable?
    private var observations = Set<AnyCancellable>()
    private var url: URL { model.dataDirectory.appendingPathComponent("day-planner.json") }
    lazy var voice = VoiceJournal(planner:self)
    init(_ model: LauncherModel) {
        self.model = model
        if VaultRecord(url).exists() {
            do { book = try JSONDecoder().decode(DayBook.self,from:VaultRecord(url).read()) }
            catch { unreadable = true; notice = "日程数据无法读取，原文件已保护。\(error.localizedDescription)" }
        }
    }
    func start() {
        guard !started else { return }
        started = true
        model.projects.didOpen = { [weak self] id in self?.projectOpened(id) }
        tick()
        clock = Timer.publish(every:1,on:.main,in:.common).autoconnect().sink { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didWakeNotification).receive(on:RunLoop.main)
            .sink { [weak self] _ in self?.tick(); self?.loadCalendar() }.store(in:&observations)
        NotificationCenter.default.publisher(for:.EKEventStoreChanged).receive(on:RunLoop.main)
            .sink { [weak self] _ in self?.loadCalendar() }.store(in:&observations)
        if book.notify { schedule() }
    }
    var writable: Bool { !unreadable && !model.store.isReadOnly }
    @discardableResult
    func change(_ update: (inout DayBook)->Void) -> Bool {
        guard writable else { notice = "日程数据为只读，未保存修改。"; return false }
        var next = book; update(&next)
        do {
            try VaultRecord(url).write(JSONEncoder().encode(next))
            book = next
            if started && (next.notify || scheduleTask != nil) { schedule() }
            return true
        } catch { notice = "保存失败 · \(error.localizedDescription)"; return false }
    }
    func item(_ id: String?) -> PlanItem? { book.plans.first { $0.id == id } }
    func create(_ title: String = "", event: Bool = false, on day: Date? = nil) {
        let now = Date()
        var value = PlanItem(title:title,event:event)
        if let day {
            let tomorrow = Calendar.current.startOfDay(for:day)
            value.due = Calendar.current.isDateInToday(day) ? now.addingTimeInterval(3600) :
                Calendar.current.date(bySettingHour:9,minute:0,second:0,of:tomorrow)
        } else if event { value.due = now.addingTimeInterval(3600) }
        if event { value.alert = value.due?.addingTimeInterval(-600) }
        editor = value
    }
    @discardableResult func save(_ input: PlanItem) -> Bool {
        var value = input
        value.title = value.title.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.title.isEmpty, !value.event || value.due != nil else { notice = "请填写标题和日程时间。"; return false }
        if value.due == nil { value.repeatMode = .none }
        if item(value.id)?.alert != value.alert || item(value.id)?.project != value.project {
            value.acknowledged = false; value.snooze = nil
        }
        guard change({ b in
            b.plans.removeAll { $0.id == value.id }; b.plans.insert(value,at:0)
        }) else { return false }
        notice = "已保存 · " + value.title
        tick()
        return true
    }
    func toggle(_ id: String, now: Date = Date()) {
        guard var value = item(id) else { return }
        if focusItem == id { focusItem = nil }
        let finishing = !value.done
        value.completed = finishing ? now : nil
        value.snooze = nil; value.acknowledged = finishing
        let next = finishing ? value.successor(after:now) : nil
        if next != nil { value.repeatMode = .none }
        change { b in
            b.plans.removeAll { $0.id == id }
            b.plans.append(value)
            if let next { b.plans.insert(next,at:0) }
        }
        tick(now)
    }
    func delete(_ id: String) {
        guard change({ $0.plans.removeAll { $0.id == id } }) else { return }
        model.store.update { $0.cards.removeAll { $0.kind == "todo" && $0.sourceID == id } }
        if focusItem == id { focusItem = nil }
        tick()
    }
    func respond(_ id: String, minutes: Int? = nil, now: Date = Date()) {
        guard var value = item(id) else { return }
        value.snooze = minutes.map { now.addingTimeInterval(Double($0*60)) }
        value.acknowledged = minutes == nil
        change { b in if let i = b.plans.firstIndex(where: { $0.id == id }) { b.plans[i] = value } }
        tick(now)
    }
    func projectOpened(_ id: String, now: Date = Date()) {
        if let project = model.projects.entries.first(where:{$0.id == id}), project.kind != "window" {
            model.memory.record(.project,project:id,now:now)
        }
        guard book.plans.contains(where: { $0.project == id && !$0.done && !$0.acknowledged && $0.snooze == nil }) else { return }
        change { b in
            for i in b.plans.indices where b.plans[i].project == id && !b.plans[i].done && !b.plans[i].acknowledged && b.plans[i].snooze == nil {
                b.plans[i].snooze = now
            }
        }
        tick(now)
    }
    var ordered: [PlanItem] {
        book.plans.sorted { a,b in
            if a.done != b.done { return !a.done }
            if a.priority != b.priority { return a.priority }
            return (a.due ?? a.fire ?? .distantFuture) < (b.due ?? b.fire ?? .distantFuture)
        }
    }
    func today(_ now: Date) -> [PlanItem] {
        let cal = Calendar.current
        return ordered.filter { plan in
            if let completed = plan.completed { return cal.isDate(completed,inSameDayAs:now) }
            guard let day = plan.due ?? plan.fire else { return true }
            return cal.compare(day,to:now,toGranularity:.day) != .orderedDescending || (plan.fire ?? .distantFuture) <= now
        }
    }
    func forDay(_ day: Date) -> [PlanItem] {
        ordered.filter { p in (p.due ?? p.fire).map { Calendar.current.isDate(day,inSameDayAs:$0) } ?? false }
    }
    func show(_ value: PlanItem) {
        highlighted = value.id; page = .all
        model.manage(.planner)
    }
    func resume(_ value: PlanItem) {
        if let id = value.scene, model.desk.scene(id) != nil { model.desk.review(id) }
        else { show(value) }
        respond(value.id)
    }
    func beginFocus(minutes: Int, itemID: String? = nil, rest: Bool = false, now: Date = Date(), quiet: Bool? = nil) {
        guard (1...180).contains(minutes), book.focus == nil else { return }
        let value = FocusBlock(title:rest ? "休息" : item(itemID)?.title ?? "自由专注",itemID:itemID,
                               rest:rest,duration:minutes*60,end:now.addingTimeInterval(Double(minutes*60)),quietOverride:quiet)
        if change({ $0.focus = value; $0.finished = nil }), !rest { model.memory.record(.focus,minutes:minutes,now:now) }
        tick(now)
    }
    func pause(_ now: Date = Date()) {
        guard var block = book.focus else { return }
        let remaining = block.remaining(now)
        if remaining == 0 { tick(now); return }
        if block.end == nil { block.end = now.addingTimeInterval(Double(remaining)); block.paused = nil }
        else { block.end = nil; block.paused = remaining }
        change { $0.focus = block }; tick(now)
    }
    func extend(_ now: Date = Date()) {
        guard var block = book.focus else { return }
        guard block.remaining(now) > 0 else { tick(now); return }
        block.duration += 300
        if let end = block.end { block.end = end.addingTimeInterval(300) }
        else { block.paused = (block.paused ?? 0)+300 }
        change { $0.focus = block }
    }
    func finish(_ now: Date = Date(), cancel: Bool = false) {
        guard let block = book.focus else { return }
        let elapsed = max(0,block.duration - block.remaining(now))
        change { b in
            if !cancel && elapsed > 0 && !block.rest {
                b.log.insert(FocusEntry(title:block.title,seconds:elapsed,date:min(now,block.end ?? now),itemID:block.itemID),at:0)
            }
            b.focus = nil; b.finished = cancel ? nil : block
        }
    }
    func dismissFinish() { change { $0.finished = nil }; tick() }
    func tick(_ now: Date = Date()) {
        if !Calendar.current.isDate(now,inSameDayAs:lastDay) {
            lastDay = now; objectWillChange.send(); loadCalendar()
        }
        if let block = book.focus,block.end != nil {
            if block.remaining(now) == 0 { finish(now) }
            else { pulse &+= 1 }
        }
        let quiet = (book.focus?.quietOverride ?? book.gentle) && book.focus?.end != nil && book.focus?.rest == false
        let pending = book.plans.filter { value in
            if quiet && !value.priority && !value.event { return false }
            return (value.fire ?? .distantFuture) <= now
        }.sorted { ($0.fire ?? .distantFuture) < ($1.fire ?? .distantFuture) }
        if pending != due { due = pending }
        let keys = Set(pending.map(\.id) + [book.finished?.id.uuidString].compactMap { $0 })
        shown.formIntersection(keys)
        guard started else { return }
        if let showing = promptKey {
            if !keys.contains(showing) || now >= promptUntil || model.desktop.panels[.nudge] == nil {
                model.desktop.close(.nudge); promptKey = nil; promptID = nil
            } else { return }
        }
        guard model.desktop.hidden.isEmpty, !model.studio.capturing, !model.studio.scrolling.active,
              !model.startVisible, !model.dictation.active, !model.assistant.voice.active, !voice.recording, NSApp.modalWindow == nil else { return }
        let next = book.finished.map { $0.id.uuidString }.flatMap { shown.contains($0) ? nil : $0 }
            ?? pending.first { !shown.contains($0.id) }?.id
        guard let next else { return }
        shown.insert(next); promptKey = next; promptID = next; promptUntil = now.addingTimeInterval(25)
        model.desktop.nudge()
    }

    func setAlerts(_ enabled: Bool) {
        guard enabled else { change { $0.notify = false }; notificationStatus = "仅在应用运行时由小乐提醒"; return }
        Task {
            do {
                let ok = try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert])
                if ok { change { $0.notify = true } }
                notificationStatus = ok ? "系统通知已开启" : "请在系统设置中允许通知"
            } catch { notificationStatus = error.localizedDescription }
        }
    }
    func schedule() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let previous = scheduleTask
        previous?.cancel()
        scheduleTask = Task { [weak self] in
            await previous?.value
            guard let self,!Task.isCancelled else { return }
            let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("day.") }
            if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers:ids) }
            guard book.notify, !Task.isCancelled else { return }
            var list = book.plans.compactMap { p -> (String,Date,String)? in
                guard var fire = p.fire, fire > Date() else { return nil }
                if (book.focus?.quietOverride ?? book.gentle) && !p.priority && !p.event, let block = book.focus,!block.rest,let end = block.end { fire = max(fire,end) }
                return (p.id,fire,p.title)
            }
            if let block = book.focus, let end = block.end { list.append((block.id.uuidString,end,block.title + " · 计时结束")) }
            for (id,fire,title) in list.sorted(by: { $0.1 < $1.1 }).prefix(60) {
                guard !Task.isCancelled else { break }
                let body = UNMutableNotificationContent()
                body.title = "小乐提醒"; body.body = title
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval:max(1,fire.timeIntervalSinceNow),repeats:false)
                do { try await center.add(UNNotificationRequest(identifier:"day."+id,content:body,trigger:trigger)) }
                catch { notificationStatus = error.localizedDescription }
            }
        }
    }

    func eventsOn(_ day: Date) -> [LocalEvent] {
        let start = Calendar.current.startOfDay(for:day)
        let end = Calendar.current.date(byAdding:.day,value:1,to:start) ?? start
        return events.filter { $0.start < end && $0.end > start }
    }
    func toggleCalendar() {
        if showApple { showApple = false; events = []; calendarStore = nil; return }
        let store = EKEventStore()
        Task {
            do {
                guard try await store.requestFullAccessToEvents() else { notice = "请到系统设置允许访问日历"; return }
                calendarStore = store; showApple = true; loadCalendar()
            } catch { notice = error.localizedDescription }
        }
    }
    func loadCalendar() {
        guard showApple, let store = calendarStore else { return }
        let cal = Calendar.current
        let day = page == .calendar ? date : Date()
        guard let month = cal.dateInterval(of:.month,for:day) else { return }
        let predicate = store.predicateForEvents(withStart:month.start.addingTimeInterval(-7*86400),
                                                  end:month.end.addingTimeInterval(14*86400),calendars:nil)
        events = store.events(matching:predicate).map {
            LocalEvent(title:$0.title ?? "日程",start:$0.startDate,end:$0.endDate,allDay:$0.isAllDay)
        }.sorted { $0.start < $1.start }
    }
}
