import EventKit
import Foundation

enum LinkSchedule {
  static func free(start: Date, minutes: Int, busy: [DateInterval]) -> Date {
    var cursor = start
    for event in busy.sorted(by: { $0.start < $1.start }) where event.end > cursor {
      if cursor.addingTimeInterval(Double(minutes) * 60) <= event.start { break }
      cursor = event.end
    }
    return cursor
  }
  static func evaluate(_ req: LinkRequest, busy: [DateInterval], calendarID: String, name: String)
    -> LinkResponse?
  {
    let start = free(start: req.date, minutes: req.minutes, busy: busy)
    guard start != req.date || req.calendarID != calendarID || req.calendarName != name else {
      return nil
    }
    var proposal = req
    proposal.calendarID = calendarID
    proposal.calendarName = name
    proposal.date = start
    let info = start == req.date ? "时段空闲" : "原时段有冲突，建议改到 " + start.formatted()
    return LinkResponse(
      .attention, info + " · 默认日历 " + name, next: "尚未写入，请核对日历、时间和标题。", revision: proposal)
  }
  @MainActor static func run(_ req: LinkRequest, id: UUID, planner: DayPlanner, allowed: () -> Bool)
    async throws -> LinkResponse
  {
    let store = EKEventStore()
    guard try await store.requestFullAccessToEvents(), allowed() else {
      throw WorkspaceError.message("未获得日历访问权限或任务已暂停，请检查系统设置。")
    }
    let cal = Calendar.current
    let day = cal.startOfDay(for: req.date)
    let end = cal.date(byAdding: .day, value: req.action == .agenda ? 1 : 8, to: day)!
    let events = store.events(
      matching: store.predicateForEvents(withStart: day, end: end, calendars: nil)
    ).filter { $0.status != .canceled && $0.endDate > $0.startDate }.sorted {
      $0.startDate < $1.startDate
    }
    let local = planner.book.plans.filter { $0.event && !$0.done }.compactMap {
      p -> DateInterval? in
      guard let start = p.due else { return nil }
      return DateInterval(start: start, duration: Double(max(1, p.minutes)) * 60)
    }
    var busy =
      events.filter { $0.availability != .free }.map {
        DateInterval(start: $0.startDate, end: $0.endDate)
      } + local
    if let until = planner.book.focus?.end, until > Date() {
      busy.append(.init(start: Date(), end: until))
    }
    if req.action == .agenda {
      let lines = events.prefix(30).map { e in
        (e.isAllDay ? "全天" : e.startDate.formatted(date: .omitted, time: .shortened)) + " · "
          + String((e.title ?? "日程").prefix(90))
      }
      let earliest = max(Date(), cal.date(byAdding: .hour, value: 9, to: day)!)
      let next = free(start: earliest, minutes: 30, busy: busy)
      let info =
        next.addingTimeInterval(1800) <= end
        ? "最近空闲 30 分钟 · " + next.formatted() : "当天没有剩余的 30 分钟空档"
      return LinkResponse(
        .verified,
        ["系统日历 · \(events.count) 项", info, lines.joined(separator: "\n")].joined(separator: "\n"))
    }
    guard let target = store.defaultCalendarForNewEvents, target.allowsContentModifications else {
      throw WorkspaceError.message("没有可写入的系统默认日历。")
    }
    let tag = "HappyLauncher · " + id.uuidString
    if let existing = events.first(where: { $0.notes == tag }) {
      guard existing.title == req.eventTitle,
        abs(existing.startDate.timeIntervalSince(req.date)) < 1
      else { throw WorkspaceError.message("已有日程发生变化，请人工核实。") }
      return LinkResponse(.verified, "已找到上次创建的日程，未重复写入 · " + req.eventTitle)
    }
    if let proposal = evaluate(
      req, busy: busy, calendarID: target.calendarIdentifier, name: target.title)
    {
      guard let proposed = proposal.revision,
        proposed.date.addingTimeInterval(Double(req.minutes) * 60) <= end
      else { throw WorkspaceError.message("未来七天内未找到完整空档。") }
      return proposal
    }
    guard allowed(), req.date > Date() else { throw WorkspaceError.message("时段已经过去或任务已暂停。") }
    let event = EKEvent(eventStore: store)
    event.title = req.eventTitle
    event.calendar = target
    event.notes = tag
    event.startDate = req.date
    event.endDate = req.date.addingTimeInterval(Double(req.minutes) * 60)
    try store.save(event, span: .thisEvent, commit: true)
    guard let identity = event.eventIdentifier, let saved = store.event(withIdentifier: identity),
      saved.title == req.eventTitle, saved.calendar.calendarIdentifier == target.calendarIdentifier,
      abs(saved.startDate.timeIntervalSince(req.date)) < 1,
      abs(saved.endDate.timeIntervalSince(event.endDate)) < 1
    else {
      return LinkResponse(.pending, "系统已接收保存请求，未能回读完整日程。请在日历中核对。")
    }
    return LinkResponse(.verified, "系统日历已回读 · " + target.title + "\n" + req.target)
  }
}
