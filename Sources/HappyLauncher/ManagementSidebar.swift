import SwiftUI

struct ManagementSidebar: View {
    @ObservedObject var model: LauncherModel
    @State private var query = ""
    @FocusState private var finding: Bool
    private var layout: SidebarLayout { model.registry.sidebar }
    private var features: [FeatureDefinition] { model.registry.features }
    private var sections: [SidebarSection] { layout.navigation(features, query: query) }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var activeID: ManagementSection {
        searching ? model.section : layout.representative(model.section, in: features)
    }

    var body: some View {
        let selected = activeID
        return VStack(spacing: 6) {
            HStack(spacing: 7) {
                HStack(spacing: 5) {
                    Button { finding = true } label: {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            .frame(width: 20, height: 22).contentShape(Rectangle())
                    }.buttonStyle(.plain).keyboardShortcut("k")
                        .accessibilityLabel("查找功能").help("查找功能 ⌘K")
                    TextField("查找功能", text: $query).textFieldStyle(.plain).focused($finding)
                        .onSubmit { if let first = sections.first?.rows.first { select(first.id) } }
                    if !query.isEmpty {
                        Button { query = ""; finding = true } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 20, height: 22).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("清空功能搜索")
                    } else if !finding {
                        Text("⌘K").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 6).frame(height: 30)
                .background(Color.launcherPanel.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(finding ? Color.launcherAccent : Color.launcherLine).allowsHitTesting(false))
                options
            }.padding(.horizontal, 12)
            ScrollViewReader { scroll in
                List(selection: Binding(get: { activeID }, set: { select($0) })) {
                    ForEach(sections) { section in
                        header(section)
                            .selectionDisabled()
                            .listRowSeparator(.hidden)
                        if searching || !layout.collapsed.contains(section.id) {
                            ForEach(section.rows) { feature in
                                row(feature, group: section.id, selected: selected == feature.id)
                            }
                            .onMove(perform: searching ? nil : { from, to in
                                model.moveRows(in: section.id, from: from, to: to)
                            })
                        }
                    }
                }
                .listStyle(.inset).scrollContentBackground(.hidden)
                .overlay {
                    if sections.isEmpty {
                        if searching { Text("没有匹配的功能").foregroundStyle(.secondary) }
                        else { Button("显示所有功能") { model.updateSidebar { $0.hidden.removeAll() } } }
                    }
                }
                .onChange(of: model.section, initial: true) { _, id in
                    query = ""
                    scroll.scrollTo(layout.representative(id, in: features))
                }
                .onChange(of: layout.integrated) { _, _ in
                    scroll.scrollTo(activeID)
                }
                .onChange(of: layout.grouped) { _, _ in
                    scroll.scrollTo(activeID)
                }
                .onChange(of: query) { _, value in
                    if value.isEmpty { scroll.scrollTo(activeID) }
                    else if let first = sections.first?.rows.first { scroll.scrollTo(first.id) }
                }
            }
            if !searching, let active = features.first(where: { $0.id == selected }),
               layout.hidden.contains(active.id) || layout.collapsed.contains(groupOf(active.id)) {
                Button {
                    reveal(active.id)
                } label: {
                    Label("当前 · " + (layout.integrated ? active.id.family?.title ?? active.title : active.title), systemImage: "eye").font(.callout)
                }.buttonStyle(.plain).help("在侧边栏显示当前功能")
            }
        }
    }

    private func groupOf(_ id: ManagementSection) -> SidebarGroup {
        layout.pinned.contains(id) ? .pinned : layout.grouped ? layout.group(for: id) : .all
    }

    private func select(_ id: ManagementSection) {
        finding = false
        if searching && id == .assistant { model.assistant.navigate(to: query) }
        model.section = layout.destination(for: id, searching: searching)
        query = ""
    }

    private var options: some View {
        Menu {
            Toggle("分列工具入口", isOn: Binding(get: { !layout.integrated }, set: { value in
                model.updateSidebar { $0.integrated = !value }
            }))
            Divider()
            Picker("排列方式", selection: Binding(get: { layout.grouped }, set: { value in
                model.updateSidebar { $0.grouped = value }
            })) {
                Text("按功能分组").tag(true)
                Text("平铺排序").tag(false)
            }.pickerStyle(.inline)
            Divider()
            Button("全部展开") { model.updateSidebar { $0.collapsed.removeAll() } }
            Button("全部折叠") {
                let groups = sections.map(\.id)
                model.updateSidebar { $0.collapsed.formUnion(groups) }
            }.disabled(searching)
            Divider()
            Menu("已隐藏 (\(layout.hidden.count))") {
                ForEach(features.filter { layout.hidden.contains($0.id) }) { feature in
                    Button(feature.title, systemImage: feature.icon) { reveal(feature.id) }
                }
                Divider()
                Button("全部显示") { model.updateSidebar { $0.hidden.removeAll(); $0.collapsed.removeAll() } }
            }.disabled(layout.hidden.isEmpty)
        } label: {
            Image(systemName: "slider.horizontal.3").frame(width: 21, height: 26)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("侧边栏选项 · 右击功能可置顶或隐藏").accessibilityLabel("侧边栏选项")
    }

    private func reveal(_ id: ManagementSection) {
        let group = groupOf(id)
        model.updateSidebar { $0.hidden.remove(id); $0.collapsed.remove(group) }
    }

    private func header(_ section: SidebarSection) -> some View {
        let closed = !searching && layout.collapsed.contains(section.id)
        return Button {
            model.updateSidebar {
                if closed { $0.collapsed.remove(section.id) }
                else { $0.collapsed.insert(section.id) }
            }
        } label: {
            HStack(spacing: 6) {
                if !searching {
                    Image(systemName: closed ? "chevron.right" : "chevron.down").frame(width: 11)
                }
                Text(section.id.title).fontWeight(.semibold)
                Spacer()
                Text("\(section.rows.count)").monospacedDigit()
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(searching)
            .padding(.top, 7).padding(.bottom, 2).font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityValue(searching ? "" : closed ? "已折叠" : "已展开")
    }

    private func row(_ feature: FeatureDefinition, group: SidebarGroup, selected: Bool) -> some View {
        let id = feature.id
        let pinned = layout.pinned.contains(id)
        let family = layout.integrated && !searching ? id.family : nil
        let members = layout.members(id, searching: searching)
        return HStack(spacing: 7) {
            Image(systemName: family?.icon ?? feature.icon).frame(width: 19)
                .foregroundStyle(selected ? Color.launcherAccent : .secondary)
            Text(family?.title ?? feature.title).lineLimit(1).minimumScaleFactor(0.86)
                .fontWeight(selected ? .semibold : .regular)
            Spacer(minLength: 0)
            Image(systemName: layout.hidden.contains(id) ? "eye.slash" : pinned ? "pin.fill" : "line.3.horizontal")
                .font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .padding(.horizontal, 5).padding(.vertical, 5)
        .listRowSeparator(.hidden)
        .contentShape(Rectangle())
        .help(searching ? "打开功能" : "拖动排序，右击可置顶、分组或隐藏")
        .tag(id).id(id)
        .contextMenu {
            Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin") {
                model.updateSidebar { layout in
                    layout.togglePin(layout.destination(for: id, searching: searching))
                    if pinned { layout.pinned.removeAll(where: members.contains) }
                }
            }
            if layout.grouped {
                Menu("移到分组") {
                    ForEach(SidebarGroup.categories) { destination in
                        Button(destination.title) {
                            model.updateSidebar { layout in
                                for page in members where !layout.hidden.contains(page) { layout.assign(page, to: destination) }
                            }
                        }
                            .disabled(destination == group)
                    }
                }
            }
            Divider()
            if layout.hidden.contains(id) {
                Button("显示在侧边栏", systemImage: "eye") { reveal(id) }
            } else {
                Button("从侧边栏隐藏", systemImage: "eye.slash") {
                    model.updateSidebar { $0.hidden.formUnion(members) }
                }
            }
        }
    }
}
