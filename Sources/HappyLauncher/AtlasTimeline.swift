import Foundation

struct AtlasMilestone: Codable, Identifiable, Sendable {
  var id = UUID()
  let title: String
  let date: Date
}
struct AtlasEvent: Identifiable, Sendable {
  let id: String
  let project: UUID
  let name: String
  let date: Date
  let category: String
  let text: String
  let icon: String
  var job: UUID?
  var milestone: UUID?
}
extension ProjectKnowledge {
  func record(_ text: String, in id: UUID, date: Date = Date()) throws {
    guard !text.leTrim.isEmpty, text.count <= 400 else {
      throw WorkspaceError.message("请填写 1–400 字。")
    }
    try edit(id) { p in
      var previous = p.milestones ?? []
      previous.insert(.init(title: text.leTrim, date: date), at: 0)
      p.milestones = Array(previous.prefix(200))
    }
  }
  func events(_ ids: Set<UUID>, filter: String = "", since: Date? = nil) -> [AtlasEvent] {
    var result = [AtlasEvent]()
    for p in projects where ids.contains(p.id) {
      func append(
        _ key: String, _ date: Date, _ category: String, _ text: String, _ icon: String,
        job: UUID? = nil, milestone: UUID? = nil
      ) {
        guard since == nil || date >= since!,
          filter.isEmpty || (p.name + category + text).leHas(filter)
        else { return }
        result.append(
          .init(
            id: p.id.uuidString + "/" + key, project: p.id, name: p.name, date: date,
            category: category, text: text, icon: icon, job: job, milestone: milestone))
      }
      for e in p.milestones ?? [] {
        append(e.id.uuidString, e.date, "决策", e.title, "flag.fill", milestone: e.id)
      }
      for file in p.scan?.pages ?? [] {
        if let date = file.modified {
          append(
            "file/" + file.path, date, file.code == nil ? "文档更新" : "代码更新", file.path,
            file.code == nil ? "doc.text" : "chevron.left.forwardslash.chevron.right")
        }
      }
      for d in p.documents {
        if let date = d.refreshed { append(d.id.uuidString, date, "飞书读取", d.name, "paperplane") }
      }
      if let g = p.git {
        for line in g.commits {
          let fields = line.split(separator: "\t", maxSplits: 2).map(String.init)
          if fields.count == 3, let date = g.timestamps?[fields[0]] {
            append(
              fields[0], date, "提交", String(fields[0].prefix(8)) + " · " + fields[2],
              "point.3.connected.trianglepath.dotted")
          }
        }
      }
      for t in tasks(p) {
        if let date = t.completed { append(t.id, date, "完成事项", t.title, "checkmark.circle.fill") }
      }
      for j in jobs(p) {
        append("start/" + j.id.uuidString, j.created, "开始任务", j.title, "play.circle", job: j.id)
        if j.state.terminal {
          append(
            "end/" + j.id.uuidString, j.updated, j.state.rawValue, j.title, "checkmark.seal",
            job: j.id)
        }
      }
    }
    return result.sorted { $0.date > $1.date }
  }
}
