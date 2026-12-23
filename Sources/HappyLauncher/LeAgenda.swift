import Foundation

@MainActor
enum LeAgenda {
  static func pending(_ planner: DayPlanner, now: Date) -> [PlanItem] {
    let booked = Set(
      planner.book.plans.compactMap { item -> String? in
        guard item.event, !item.done, let start = item.due,
          start.addingTimeInterval(Double(item.minutes) * 60) > now
        else { return nil }
        return item.scheduledTask
      })
    return planner.today(now).filter { !$0.done && !$0.event && !booked.contains($0.id) }
  }
  static func occupied(_ planner: DayPlanner, now: Date) -> [DateInterval] {
    var slots = planner.book.plans.compactMap { item -> DateInterval? in
      guard item.event, !item.done, let d = item.due else { return nil }
      return DateInterval(start: d, duration: Double(max(1, item.minutes)) * 60)
    }
    if planner.showApple {
      slots += planner.events.filter { $0.end > $0.start }.map {
        DateInterval(start: $0.start, end: $0.end)
      }
    }
    if let end = planner.book.focus?.end, end > now { slots.append(.init(start: now, end: end)) }
    return slots.sorted { $0.start < $1.start }
  }
  static func schedule(_ model: LauncherModel, now: Date, horizon: Int?) throws -> [LeStep] {
    let pending = pending(model.planner, now: now)
    guard !pending.isEmpty else { throw WorkspaceError.message("今天没有尚未排入日程的待办。") }
    let duration = model.memory.focusLength(now)
    let busy = occupied(model.planner, now: now)
    guard (5...1440).contains(horizon ?? 480) else {
      throw WorkspaceError.message("请指定 5 分钟到 24 小时的规划范围。")
    }
    let end =
      horizon.map { now.addingTimeInterval(Double($0 * 60)) }
      ?? Calendar.current.dateInterval(of: .day, for: now)!.end
    var cursor = Date(timeIntervalSince1970: (floor(now.timeIntervalSince1970 / 300) + 1) * 300)
    var result = [LeStep]()
    for item in pending.prefix(6) {
      for slot in busy where slot.end > cursor {
        if cursor.addingTimeInterval(Double(duration * 60)) <= slot.start { break }
        cursor = slot.end
      }
      let finish = cursor.addingTimeInterval(Double(duration * 60))
      guard finish <= end else { break }
      var step = LeStep(.event, "专注 · " + item.title)
      step.scheduledTask = item.id
      step.when = cursor
      step.minutes = duration
      let late = item.due.map { $0 < finish } ?? false
      step.details = (item.priority ? "重要待办" : "待办") + (late ? " · 预计超出截止时间" : "") + " · 保留原待办与提醒"
      result.append(step)
      cursor = finish.addingTimeInterval(300)
    }
    guard !result.isEmpty else {
      throw WorkspaceError.message("时段里放不下一轮 \(duration) 分钟的专注，可延长规划范围或调整专注偏好。")
    }
    return result
  }
  static func check(_ steps: [LeStep], planner: DayPlanner, now: Date) throws {
    var busy = occupied(planner, now: now)
    for step in steps where step.verb == .event {
      guard let when = step.when, when > now, (1...1440).contains(step.minutes) else {
        throw WorkspaceError.message("请检查日程开始时间与时长。")
      }
      let end = when.addingTimeInterval(Double(step.minutes * 60))
      guard !busy.contains(where: { $0.start < end && $0.end > when }) else {
        throw WorkspaceError.message("日程有冲突，请调整时间或重新规划。")
      }
      busy.append(.init(start: when, end: end))
    }
  }
}
