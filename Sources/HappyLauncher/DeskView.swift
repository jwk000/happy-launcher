import SwiftUI

struct DeskView: View {
    @ObservedObject var desk: WorkDesk
    @ObservedObject var projects: ProjectController
    var showProjects = false
    @State private var removing: WorkScene?
    private var model: LauncherModel { desk.model }
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack(spacing:13) {
                ToolNavigation(model: model, family: .workplace)
                Spacer()
                Button("添加工程…") { projects.chooseProject() }.disabled(model.store.isReadOnly || desk.busy)
                Button("保存现场…", systemImage: "plus") { desk.capture = SceneCapture() }
                    .disabled(desk.busy).buttonStyle(LauncherActionStyle())
            }
            HStack {
                Text(showProjects ? "为工程绑定窗口，或将常用入口贴到开始屏幕。" : "勾选窗口即可布局，也可以保存现场供稍后恢复。")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !showProjects && !projects.permission { Button("允许辅助功能…") { projects.requestPermission() } }
                if !desk.undoFrames.isEmpty || !desk.undoPanels.isEmpty { Button("撤销上次布局") { desk.undo() } }
                Button("刷新窗口",systemImage:"arrow.clockwise") { desk.scan() }
            }.disabled(desk.busy)
            if showProjects {
                ProjectsManagementView(model: model, store: model.store, projects: projects)
            } else if desk.tab == 0 { scenes } else { layout }
            HStack {
                if desk.busy { ProgressView().controlSize(.small) }
                Text(desk.status.isEmpty ? "只恢复已匹配的窗口，不自动运行命令、打开麦克风或发送内容。" : desk.status)
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
            }
        }.padding(24)
        .onAppear { desk.scan() }
        .onChange(of: projects.selection) { _, id in
            if id != nil, !showProjects { model.section = .projects }
        }
        .onChange(of: projects.page) { _, page in
            if page == "当前窗口" { desk.tab = 1; model.section = .desk }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in desk.scan() }
        .sheet(item:$desk.capture) { options in CaptureView(desk:desk,options:options).launcherPresentation() }
        .sheet(item:$desk.reviewing) { value in RestoreView(desk:desk,projects:projects,scene:value.scene).launcherPresentation() }
        .confirmationDialog("删除现场和随附的图片及文字快照？",isPresented:Binding(get:{removing != nil},set:{if !$0 {removing=nil}}),presenting:removing) { value in
            Button("删除「\(value.name)」",role:.destructive) { desk.remove(value) }
        }
    }
    @ViewBuilder private var scenes: some View {
        if desk.scenes.isEmpty {
            ContentUnavailableView {
                Label("保存下班前的工作现场",systemImage:"rectangle.3.group")
            } description: {
                Text("记录工程、窗口和下一步，次日从小乐的提醒中继续。")
            } actions: { Button("选择要保存的窗口") { desk.tab = 1 } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .launcherCard()
        } else {
            ScrollView {
                LazyVGrid(columns:[GridItem(.adaptive(minimum:340),spacing:14)],spacing:14) {
                    ForEach(desk.scenes) { scene in
                        VStack(alignment:.leading,spacing:12) {
                            HStack {
                                Text(scene.name).font(.title3.bold()).lineLimit(1); Spacer()
                                Menu {
                                    ScreenPin(model, "scene", scene.id.uuidString, inMenu: true)
                                    Button("创建关联待办…") {
                                        model.manage(.planner)
                                        model.planner.editor = PlanItem(title:scene.next.isEmpty ? "继续 "+scene.name : scene.next,scene:scene.id.uuidString)
                                    }
                                    Button("删除…",role:.destructive) { removing = scene }
                                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            }
                            SceneMap(scene:scene).frame(height:100)
                            Text(scene.next.isEmpty ? "尚未填写下一步" : scene.next).lineLimit(2).frame(height:36,alignment:.top)
                            Text("\(scene.windows.count) 个窗口 · \(scene.notes.count) 张便签 · \(scene.materials.count) 项材料").foregroundStyle(.secondary)
                            HStack {
                                Text(scene.saved.formatted()).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("预览恢复",systemImage:"arrow.uturn.backward") { desk.review(scene.id.uuidString) }.buttonStyle(LauncherActionStyle())
                            }
                        }.padding(16).launcherCard(radius: 15)
                    }
                }.disabled(desk.busy)
            }
        }
    }
    private var layout: some View {
        HStack(alignment:.top,spacing:16) {
            VStack(alignment:.leading) {
                HStack {
                    Text("运行中的窗口").font(.headline)
                    Spacer()
                    Button("全选") { desk.picked = Set(projects.windows.map(\.id)); desk.selectedPanels = Set(desk.localPanels) }
                    Button("清空") { desk.picked.removeAll(); desk.selectedPanels = [] }
                }
                if !projects.notice.isEmpty {
                    Text(projects.notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                ScrollView {
                    LocalWindowRows(desk:desk,desktop:model.desktop)
                    WindowRows(desk:desk,projects:projects,showActions:true)
                }
            }
            ScrollView {
                VStack(alignment:.leading,spacing:13) {
                    Text("移动到显示器").font(.headline)
                    Picker("显示器",selection:$desk.display) {
                        Text("主显示器").tag("")
                        ForEach(DeskScreen.displays) { screen in Text(screen.name).tag(screen.id) }
                    }.labelsHidden()
                    LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:8) {
                        ForEach(Tile.allCases,id:\.self) { tile in
                            Button { desk.arrange(tile) } label: {
                                VStack(spacing:4) {
                                    TilePreview(tile:tile).frame(width:58,height:31)
                                    Text(tile.rawValue).font(.caption)
                                }.frame(maxWidth:.infinity).padding(.vertical,4)
                            }.disabled(desk.count == 0 || (desk.count != 1 && tile != .grid))
                        }
                    }
                    Text("选择一个窗口进行分屏，选多个可平铺。全屏和有尺寸限制的窗口可能无法按目标调整。").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(12).frame(width:280).launcherCard(radius: 14)
        }.disabled(desk.busy)
    }
}

private struct LocalWindowRows: View {
    @ObservedObject var desk: WorkDesk
    @ObservedObject var desktop: FloatingWindows
    var body: some View {
        ForEach(desk.localPanels,id:\.self) { id in
            Toggle(isOn:Binding(get:{desk.selectedPanels.contains(id)},set:{ checked in
                if checked { desk.selectedPanels.insert(id) } else { desk.selectedPanels.remove(id) }
            })) {
                Label("悬浮窗 · " + desk.panelName(id),systemImage:"pip.enter").lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
            }.toggleStyle(.checkbox).padding(10).background(Color.launcherAccent.opacity(0.08),in:RoundedRectangle(cornerRadius:9))
        }
    }
}

private struct WindowRows: View {
    @ObservedObject var desk: WorkDesk
    @ObservedObject var projects: ProjectController
    var showActions = false
    var body: some View {
        LazyVStack(alignment:.leading,spacing:6) {
            if projects.windows.isEmpty {
                Text(projects.permission ? "暂无可用窗口" : "管理其他应用的窗口需要辅助功能权限。仍可保存项目、材料和便签。")
                    .foregroundStyle(.secondary).padding()
            }
            ForEach(projects.windows) { w in
                HStack {
                    Toggle(isOn: Binding(get: { desk.picked.contains(w.id) }, set: { enabled in
                        if enabled { desk.picked.insert(w.id) } else { desk.picked.remove(w.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(w.appName).font(.headline).lineLimit(1)
                            Text(w.title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            if showActions, let path = w.document {
                                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.toggleStyle(.checkbox)
                    if showActions {
                        Button("切回") { desk.model.activateWindow(w) }
                        Menu("收藏与绑定") {
                            Button("收藏窗口") { projects.bookmark(w) }
                            Button("收藏应用") { projects.bookmark(w, applicationOnly: true) }
                            let entries = projects.entries.filter { $0.appBundleID == w.appBundleID }
                            if !entries.isEmpty {
                                Divider()
                                ForEach(entries) { entry in
                                    Button("绑定到 " + entry.title) { projects.bind(w, to: entry) }
                                }
                            }
                        }.fixedSize().disabled(projects.store.isReadOnly || w.appBundleID.isEmpty)
                    }
                }.padding(9).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
            }
        }
    }
}

private struct TilePreview: View {
    let tile: Tile
    var body: some View {
        Canvas { ctx,size in
            let r = CGRect(origin:.zero,size:size)
            ctx.fill(Path(roundedRect:r,cornerRadius:4),with:.color(.secondary.opacity(0.16)))
            let virtual = CGRect(x:0,y:0,width:size.width*4,height:size.height*4)
            for i in 0..<(tile == .grid ? 4 : 1) {
                let frame = tile.frame(in:virtual,index:i,count:4).applying(CGAffineTransform(scaleX:0.25,y:0.25))
                ctx.fill(Path(roundedRect:frame,cornerRadius:3),with:.color(Color.launcherAccent))
            }
        }
    }
}

private struct SceneMap: View {
    let scene: WorkScene
    var body: some View {
        HStack(spacing:10) {
            if scene.windows.isEmpty {
                Label(scene.materials.isEmpty ? "工作空间" : "接力材料",systemImage:"square.stack.3d.up")
                    .foregroundStyle(.secondary).frame(maxWidth:.infinity)
            }
            ForEach(Array(Set(scene.windows.map(\.frame.display))).sorted(),id:\.self) { display in
                GeometryReader { geo in
                    ForEach(scene.windows.filter { $0.frame.display == display }) { win in
                        let rect = win.frame.relative
                        Text(win.name).font(.caption2).lineLimit(1).foregroundStyle(Color.onLauncherAccent)
                            .frame(width:max(1,rect.width*geo.size.width),height:max(1,rect.height*geo.size.height))
                            .background(Color.launcherAccent,in:RoundedRectangle(cornerRadius:5))
                            .overlay(RoundedRectangle(cornerRadius:5).stroke(Color.launcherLine))
                            .offset(x:rect.minX*geo.size.width,y:rect.minY*geo.size.height)
                    }
                }.clipped()
            }
        }.padding(10).launcherPanel(radius: 11)
    }
}

struct SceneCard: View {
    @ObservedObject var desk: WorkDesk
    let card: CardPlacement
    var body: some View {
        if let value = desk.scene(card.sourceID) {
            if card.size.showsDetails { SceneMap(scene:value).frame(height:85) }
            Text(value.next.isEmpty ? value.saved.formatted() : value.next).lineLimit(1)
            Button("继续工作 · \(value.windows.count) 个窗口") { desk.review(card.sourceID) }
        } else { Text("现场已移除") }
    }
}


private struct CaptureView: View {
    @ObservedObject var desk: WorkDesk
    @State var options: SceneCapture
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            Text("保存工作现场").font(.title2.bold())
            VoiceTextField("现场名称",text:$options.name)
            VoiceTextField("下一步要做什么？",text:$options.next)
            Picker("关联工程或应用",selection:$options.project) {
                Text("不关联").tag(String?.none)
                ForEach(desk.model.projects.entries) { Text($0.title).tag(Optional($0.id)) }
            }
            HStack {
                Toggle("当前工作空间",isOn:$options.workspace)
                Toggle("浮动便签的位置",isOn:$options.notes)
                Toggle("比较参数",isOn:$options.comparison).disabled((try? desk.model.comparisonDraft.preset()) == nil)
            }
            Toggle("保存接力盘选中内容 · \(desk.model.handoff.selection.count) 项",isOn:$options.materials)
                .disabled(desk.model.handoff.selection.isEmpty)
            Text("文字、图片随现场保存在本机，文件保留引用。所选窗口会保存标题和文档标识。").font(.caption).foregroundStyle(.secondary)
            Text("已选 \(desk.chosen.count) 个窗口").font(.headline)
            ScrollView { WindowRows(desk:desk,projects:desk.model.projects) }.frame(height:160)
            HStack {
                Toggle("创建待办并提醒继续",isOn:$options.remind)
                if options.remind { DatePicker("",selection:$options.date).labelsHidden() }
            }
            HStack {
                Text(desk.status).foregroundStyle(.secondary).lineLimit(2).font(.caption)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { desk.save(options) }.buttonStyle(LauncherActionStyle()).keyboardShortcut(.defaultAction)
                    .disabled(options.name.trimmingCharacters(in:.whitespaces).isEmpty)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:570).disabled(desk.busy).interactiveDismissDisabled(desk.busy)
    }
}

private struct RestoreView: View {
    @ObservedObject var desk: WorkDesk
    @ObservedObject var projects: ProjectController
    let scene: WorkScene
    @Environment(\.dismiss) private var dismiss
    @State private var windows = true
    @State private var materials = true
    @State private var notes = true
    @State private var space = true
    @State private var comparison = false
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("继续 · \(scene.name)").font(.title2.bold()).lineLimit(1)
            if !scene.next.isEmpty { Label(scene.next,systemImage:"arrow.right.circle.fill").foregroundStyle(Color.launcherAccent).lineLimit(3) }
            if let id = scene.project {
                if let project = projects.entries.first(where:{$0.id == id}) {
                    HStack {
                        Text(project.title).lineLimit(1)
                        Button("打开工程或应用") { projects.open(project) { desk.scan() } }
                    }
                    Text(projects.notice).font(.caption).lineLimit(2)
                } else { Text("关联的工程入口已移除").foregroundStyle(.orange) }
            }
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    if let id = scene.workspace {
                        Toggle("工作空间 · " + (desk.model.store.data.workspaces.first(where:{$0.id == id})?.name ?? "已移除"),isOn:$space)
                    }
                    if !scene.notes.isEmpty {
                        Toggle("恢复便签位置 · \(scene.notes.count) 张",isOn:$notes)
                        ForEach(scene.notes.keys.sorted(),id:\.self) { id in
                            Text(desk.model.store.data.notes.first(where:{$0.id == id})?.title ?? "便签已移除").font(.caption)
                        }
                    }
                    if let pair = scene.comparison { Toggle("替换当前比较草稿 · \(pair.title)",isOn:$comparison) }
                    if !scene.materials.isEmpty {
                        Toggle("追加到接力盘 · \(scene.materials.count) 项",isOn:$materials)
                        ForEach(scene.materials) { item in
                            HStack {
                                Text(item.name).lineLimit(1); Spacer()
                                if let message = item.issue(in:desk.folder(scene.id)) { Text(message+" · 跳过").foregroundStyle(.orange) }
                            }.font(.callout)
                        }
                    }
                    if !scene.windows.isEmpty {
                        HStack {
                            Toggle("恢复窗口布局",isOn:$windows)
                            Spacer()
                            if !projects.permission { Button("辅助功能…") { projects.requestPermission() } }
                            Button("刷新匹配") { desk.scan() }
                        }
                        ForEach(scene.windows) { stamp in
                            HStack {
                                Text(stamp.name+" · "+stamp.title).lineLimit(1)
                                Spacer()
                                if stamp.match(projects.windows) != nil {
                                    Text(DeskScreen.displays.contains { $0.id == stamp.frame.display } ? "已匹配" : "转到主屏").foregroundStyle(Color.launcherAccent)
                                } else {
                                    Text("未匹配").foregroundStyle(.orange)
                                    if !stamp.bundle.isEmpty,let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:stamp.bundle) {
                                        Button("打开应用") { NSWorkspace.shared.open(url) }
                                    }
                                }
                            }.font(.callout)
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
            }.frame(maxHeight:330)
            Text("未匹配窗口会跳过。可手动打开原文档后刷新匹配。此操作不会关闭其他窗口。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("恢复所选") { desk.restore(scene,layout:windows,materials:materials,notes:notes,workspace:space,comparison:comparison) }
                    .buttonStyle(LauncherActionStyle())
            }
        }.padding(24).frame(width:565)
    }
}
