import SwiftUI

enum SidebarGroup: String, CaseIterable, Identifiable {
    case pinned, assistant, daily, tools, development, media, system, all, matches
    var id: Self { self }
    static let categories: [Self] = [.assistant, .daily, .tools, .development, .media, .system]
    var title: String {
        switch self {
        case .pinned: "置顶"
        case .assistant: "智能助手"
        case .daily: "日常工作"
        case .tools: "效率工具"
        case .development: "开发工具"
        case .media: "娱乐"
        case .system: "系统管理"
        case .all: "全部功能"
        case .matches: "搜索结果"
        }
    }
}

extension ManagementSection {
    var defaultGroup: SidebarGroup {
        switch self {
        case .assistant, .activities: .assistant
        case .planner, .desk, .projects, .notes, .clipboard: .daily
        case .handoff, .shots, .imageCompare, .batch, .diskScan, .textTools, .translation, .search, .dictation, .journal, .files: .tools
        case .commands, .git: .development
        case .music: .media
        case .devices, .workspace, .privacy, .settings: .system
        }
    }

    // Previous page titles remain valid for search and spoken navigation.
    var formerTitles: [String] {
        switch self {
        case .commands: ["命令行"]
        case .devices: ["文件同步"]
        case .music: ["听歌", "听歌播放器"]
        case .activities: ["任务与悬浮窗", "悬浮窗"]
        case .planner: ["今天与专注"]
        case .desk: ["现场与窗口布局"]
        default: []
        }
    }

    var navigationAliases: [String] {
        let tabs: [String] = switch self {
        case .assistant: AssistantArea.allCases.flatMap(\.aliases)
        case .settings: ["通用", "通用设置"]
        case .search: ["万能搜索设置", "万能搜索配置", "搜索设置", "搜索配置"]
        case .privacy: ["隐私设置", "隐私安全"]
        case .projects: ["工程入口"]
        case .diskScan: ["磁盘扫描", "磁盘占用", "硬盘空间"]
        case .desk: ["我的现场", "当前窗口与布局"]
        case .textTools: ["文本处理"]
        case .dictation: ["实时听写"]
        case .journal: ["录音与记录"]
        default: []
        }
        return formerTitles + tabs + [familyName].compactMap { $0 }
    }

    var keywords: String {
        let extra: String = switch self {
        case .assistant: "问小乐 语音指令 自然语言 小乐智能助手 assistant 技能 持续任务 知识库"
        case .planner: "日程 日历 专注计时 番茄钟 提醒 待办 todo focus"
        case .desk: "布局 窗口分屏 恢复现场 scene layout"
        case .handoff: "接力盘 工作流 中转 跨应用 handoff workflow"
        case .shots: "OCR 文字识别 截图 贴图 长截图 取色 裁剪 标注 脱敏 screenshot"
        case .imageCompare: "图片对比 比对 像素差异 拼接 长图 diff"
        case .batch: "批量重命名 批处理 ZIP 压缩 重复文件 图片缩放 转码 PDF 合并 拆分"
        case .textTools: "去重 排序 正则 替换 JSON Base64 URL CSV TSV 表格比较 SHA256"
        case .devices: "传输 设备配对 配置同步 收件箱"
        case .files: "收藏 比较 合并 预设"
        case .diskScan: "磁盘空间 硬盘占用 目录大小 大文件 扇形图 矩形图 disk sniffer spacesniffer daisydisk"
        case .search: "应用别名 搜索目录 目录与索引 Spotlight 搜索快捷键 最近使用"
        case .privacy: "隐私模式 权限 剪贴板 语音与听写 联网与设备 密码备份 恢复 导出 数据目录 自动粘贴"
        case .workspace: "卡片 工作空间"
        case .settings: "快捷键 主题 外观"
        case .dictation: "转写 麦克风"
        case .journal: "本地录音 语音历史"
        case .activities: "桌面小乐 悬浮球 桌面与悬浮窗 后台任务 等待确认 我的待办 已完成"
        default: ""
        }
        return (navigationAliases + [extra]).joined(separator: " ")
    }
}

struct SidebarSection: Identifiable {
    let id: SidebarGroup
    let rows: [FeatureDefinition]
}

struct SidebarLayout {
    static let key = "managementSidebar.v1"
    var integrated: Bool
    var grouped: Bool
    var collapsed: Set<SidebarGroup>
    var hidden: Set<ManagementSection>
    var pinned: [ManagementSection]
    private var overrides: [String: String]

    init(defaults: UserDefaults) {
        let data = defaults.dictionary(forKey: Self.key) ?? [:]
        integrated = data["integrated"] as? Bool ?? true
        grouped = data["grouped"] as? Bool ?? (defaults.stringArray(forKey: "managementFeatureOrder") == nil)
        collapsed = Set((data["collapsed"] as? [String] ?? []).compactMap(SidebarGroup.init(rawValue:)))
        hidden = Set((data["hidden"] as? [String] ?? []).compactMap(ManagementSection.init(rawValue:)))
        if data["integrated"] == nil, hidden.contains(.dictation) { hidden.insert(.journal) }
        pinned = []
        overrides = data["groups"] as? [String: String] ?? [:]
        for name in data["pinned"] as? [String] ?? [] {
            if let id = ManagementSection(rawValue: name), !pinned.contains(id) { pinned.append(id) }
        }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(["integrated": integrated, "grouped": grouped, "collapsed": collapsed.map(\.rawValue),
                      "hidden": hidden.map(\.rawValue), "pinned": pinned.map(\.rawValue),
                      "groups": overrides] as [String: Any], forKey: Self.key)
    }

    func group(for id: ManagementSection) -> SidebarGroup {
        if let value = overrides[id.rawValue], let group = SidebarGroup(rawValue: value),
           SidebarGroup.categories.contains(group) { return group }
        return id.defaultGroup
    }

    mutating func assign(_ id: ManagementSection, to group: SidebarGroup) {
        guard SidebarGroup.categories.contains(group) else { return }
        overrides[id.rawValue] = group == id.defaultGroup ? nil : group.rawValue
        pinned.removeAll { $0 == id }
        hidden.remove(id)
        collapsed.remove(group)
    }

    mutating func togglePin(_ id: ManagementSection) {
        if pinned.contains(id) {
            pinned.removeAll { $0 == id }
            collapsed.remove(grouped ? group(for: id) : .all)
        } else {
            pinned.append(id)
            hidden.remove(id)
            collapsed.remove(.pinned)
        }
    }

    @MainActor func sections(_ features: [FeatureDefinition], query: String = "") -> [SidebarSection] {
        let words = query.split(whereSeparator: \.isWhitespace)
        if !words.isEmpty {
            var matches = features.filter { feature in
                let text = feature.title + " " + feature.id.keywords
                return words.allSatisfy { text.localizedStandardContains(String($0)) }
            }
            let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = matches.firstIndex(where: { $0.title == name || $0.id.navigationAliases.contains(name) }) {
                let match = matches.remove(at: exact)
                matches.insert(match, at: 0)
            }
            return matches.isEmpty ? [] : [SidebarSection(id: .matches, rows: matches)]
        }
        let visible = features.filter { !hidden.contains($0.id) }
        let groups: [SidebarGroup] = [.pinned] + (grouped ? SidebarGroup.categories : [.all])
        return groups.compactMap { group in
            let rows = group == .pinned
                ? pinned.compactMap { id in visible.first { $0.id == id } }
                : visible.filter { !pinned.contains($0.id) && (group == .all || self.group(for: $0.id) == group) }
            return rows.isEmpty ? nil : SidebarSection(id: group, rows: rows)
        }
    }
}
