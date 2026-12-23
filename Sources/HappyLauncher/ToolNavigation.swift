import SwiftUI

/// Sidebar grouping is a presentation choice. Cards, search and commands still address leaf pages.
enum ToolFamily: CaseIterable {
    case images, files, workplace, voice, text, settings

    var pages: [ManagementSection] {
        switch self {
        case .images: [.shots, .imageCompare]
        case .files: [.files, .batch, .diskScan]
        case .workplace: [.desk, .projects]
        case .voice: [.dictation, .journal]
        case .text: [.textTools, .translation]
        case .settings: [.settings, .search, .privacy]
        }
    }

    var title: String {
        switch self {
        case .images: "图片工具"
        case .files: "文件工具"
        case .workplace: "工作现场"
        case .voice: "语音中心"
        case .text: "文本工具"
        case .settings: "设置"
        }
    }

    var icon: String {
        switch self {
        case .images: "photo.on.rectangle"
        case .files: "folder"
        case .workplace: "rectangle.3.group"
        case .voice: "waveform"
        case .text: "text.alignleft"
        case .settings: "gearshape"
        }
    }
}

extension ManagementSection {
    var family: ToolFamily? { ToolFamily.allCases.first { $0.pages.contains(self) } }
    var familyName: String? {
        guard let family, family.pages.first == self else { return nil }
        return family.title
    }
}

extension SidebarLayout {
    /// Choose a visible representative without rewriting the user's original order or per-page preferences.
    @MainActor func navigation(_ features: [FeatureDefinition], query: String = "") -> [SidebarSection] {
        if !integrated || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return sections(features, query: query)
        }
        let visible = features.filter { !hidden.contains($0.id) }
        var selected = Set<ManagementSection>()
        for family in ToolFamily.allCases {
            let candidates = visible.filter { $0.id.family == family }.map(\.id)
            // Search originally precedes Settings in a different group. Keep the Settings
            // row in System unless the user chose a pin, a custom group or hid the row.
            let preferred = family == .settings ? [.settings, .privacy, .search].filter(candidates.contains) : candidates
            let first = pinned.first(where: candidates.contains)
                ?? preferred.first(where: { group(for: $0) != $0.defaultGroup })
                ?? preferred.first
            if let first { selected.insert(first) }
        }
        return sections(visible.filter { $0.id.family == nil || selected.contains($0.id) })
    }

    @MainActor func representative(_ id: ManagementSection, in features: [FeatureDefinition]) -> ManagementSection {
        guard integrated, let family = id.family else { return id }
        return navigation(features).flatMap(\.rows).first { $0.id.family == family }?.id ?? id
    }

    func destination(for id: ManagementSection, searching: Bool) -> ManagementSection {
        guard integrated, !searching, !pinned.contains(id), let family = id.family else { return id }
        return family.pages.first { !hidden.contains($0) } ?? id
    }

    func members(_ id: ManagementSection, searching: Bool) -> [ManagementSection] {
        integrated && !searching ? (id.family?.pages ?? [id]) : [id]
    }
}

/// Shared heading and tab strip. The bodies retain their original controllers and permission checks.
struct ToolNavigation: View {
    @ObservedObject var model: LauncherModel
    let family: ToolFamily

    var body: some View {
        HStack(spacing: 18) {
            LauncherHeading(title: family.title, icon: family.icon).fixedSize()
            switch family {
            case .files:
                FileToolTabs(model: model)
            case .workplace:
                WorkTabs(model: model, desk: model.desk)
            default:
                Picker(family.title, selection: $model.section) {
                    ForEach(family.pages) { id in
                        Text(label(id)).tag(id)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
        }
    }

    private func label(_ id: ManagementSection) -> String {
        switch id {
        case .settings: "通用"
        case .textTools: "文本处理"
        case .dictation: "实时听写"
        case .journal: "录音与记录"
        default: model.registry.features.first { $0.id == id }?.title ?? ""
        }
    }
}

private struct FileToolTabs: View {
    @ObservedObject var model: LauncherModel
    private enum Tab: Hashable { case library(FilesPage), batch, diskScan }

    var body: some View {
        Picker("文件工具", selection: Binding<Tab>(
            get: {
                switch model.section {
                case .batch: .batch
                case .diskScan: .diskScan
                default: .library(model.filesPage)
                }
            },
            set: { tab in
                switch tab {
                case .library(let page): model.filesPage = page; model.section = .files
                case .batch: model.section = .batch
                case .diskScan: model.section = .diskScan
                }
            }
        )) {
            ForEach(FilesPage.allCases, id: \.self) { page in
                Text(page == .history ? "比较历史" : page == .presets ? "比较预设" : page.rawValue).tag(Tab.library(page))
            }
            Text("批量文件").tag(Tab.batch)
            Text("硬盘扫描").tag(Tab.diskScan)
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }
}

private struct WorkTabs: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var desk: WorkDesk

    var body: some View {
        Picker("工作现场", selection: Binding(
            get: { model.section == .projects ? 2 : desk.tab },
            set: { value in
                if value == 2 { model.section = .projects }
                else { desk.tab = value; model.section = .desk }
            }
        )) {
            Text("我的现场 · \(desk.scenes.count)").tag(0)
            Text("工程入口").tag(2)
            Text("当前窗口与布局 · \(desk.count)").tag(1)
        }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(desk.busy)
    }
}
