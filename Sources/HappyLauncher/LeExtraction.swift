import Foundation

struct LeCandidate: Identifiable, Sendable {
    let id = UUID()
    var title: String
    let original: String
    let origin: String
    var selected = true
}

enum LeExtraction {
    // Material is data only. Text never re-enters the command interpreter.
    static func candidates(_ values: [HandoffItem]) throws -> [LeCandidate] {
        var seen = Set<String>()
        var items = [LeCandidate]()
        var size = 0
        for item in values {
            try Task.checkCancellation()
            let text:String
            switch item.content {
            case .text(let s): text = s
            case .image(let image): text = try image.recognize()
            case .file: text = item.kind.isImage ? try item.image().recognize() : try TextTools.read(item.file())
            }
            size += text.utf8.count
            guard size <= TextRule.limit else { throw WorkspaceError.message("请分批提取，文字合计上限为 4 MiB。") }
            let lines = text.split(whereSeparator:\.isNewline)
            guard lines.count <= 4000 else { throw WorkspaceError.message("单份内容超过 4000 行，请先筛选。") }
            for line in lines {
                let original = String(line.prefix(500)).leTrim
                if original.isEmpty || original.leHas("[x]","[√]","☑","已完成","已解决") { continue }
                let bullet = #"^(?:[-*•·]\s*)?(?:\[\s*\]|☐|□|[0-9]{1,3}[、.)）\s]+|待办(?:事项)?|行动项|TODO|需要|跟进事项|请)\s*[：:]?\s*"#
                let clean = original.leStrip(bullet).leStrip(#"^[-*•]\s+"#).leTrim
                let marked = clean != original || !clean.leMatch(#"^(检查|核对|修复|调整|确认|跟进|提交|更新|整理|验收|联系|补充|安排|测试|准备|完成|处理|复查)"#).isEmpty
                guard marked, !clean.isEmpty, seen.insert(clean.leKey).inserted else { continue }
                let origin = item.kind.isFile || item.kind.isImage ? item.label : item.source
                items.append(LeCandidate(title:String(clean.prefix(120)),original:original,origin:origin))
                if items.count >= 30 { return items }
            }
        }
        if items.isEmpty { throw WorkspaceError.message("没有找到明确的待办。试试用序号、复选框或「待办」标记事项。") }
        return items
    }
}
