import SwiftUI

struct HandoffWorkspace: View {
    @ObservedObject var center: HandoffCenter
    @State private var removing: HandoffFlow?
    private var model: LauncherModel { center.model }
    var body: some View {
        VStack(spacing:16) {
            ToolsHeading(model:model,section:.handoff,subtitle:"分次拖入素材，勾选后按列表顺序处理。可将单项拖回其他应用。")
            HStack(alignment:.top,spacing:16) {
                HandoffTray(center:center,compact:false)
                    .padding(15).frame(maxWidth:.infinity,maxHeight:.infinity)
                    .launcherCard(radius: 16)
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        Label("快捷工作流",systemImage:"arrow.triangle.branch").font(.headline)
                        Spacer()
                        Button("自动化") {
                            model.assistant.navigate(to: "自动化")
                            model.manage(.assistant)
                        }
                        HandoffShortcut(key:model.hotKey)
                        Button("新建",systemImage:"plus") { center.editing = HandoffFlow() }
                            .buttonStyle(LauncherActionStyle())
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:10) {
                                if let last = center.last {
                                    Text("上次操作").font(.caption.bold()).foregroundStyle(.secondary)
                                    flowRow(last, recent:true)
                                }
                                if !center.saved.isEmpty {
                                    Text("我的工作流").font(.caption.bold()).foregroundStyle(.secondary)
                                    ForEach(center.saved) { flowRow($0) }
                                }
                                Text("内置工作流").font(.caption.bold()).foregroundStyle(.secondary)
                                ForEach(HandoffFlow.samples) { flowRow($0) }
                            }
                        }
                        .onChange(of: center.highlightedFlow, initial: true) { _, id in
                            if let id { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                    Text("工作流保存在本机，只记步骤和参数。拖到工作流卡片时只处理本次拖入的内容。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }.frame(minWidth:315,maxWidth:390)
            }
        }.padding(24)
        .sheet(item:$center.editing) { value in HandoffEditor(center:center,flow:value) }
        .sheet(item:$center.draft) { draft in HandoffSend(center:center,devices:model.devices,draft:draft).launcherPresentation() }
        .confirmationDialog("删除工作流及对应快捷卡片？",isPresented:Binding(get:{removing != nil},set:{if !$0 {removing=nil}}),presenting:removing) { value in
            Button("删除「\(value.name)」",role:.destructive) {
                do { try center.save(value,removing:true) } catch { center.status = error.localizedDescription }
            }
        }
    }
    private func flowRow(_ flow: HandoffFlow, recent: Bool = false) -> some View {
        let builtIn = HandoffFlow.samples.contains { $0.id == flow.id }
        let reason = failure(flow)
        return HStack(spacing:10) {
            Image(systemName:flow.destination.icon).font(.title3).foregroundStyle(Color.launcherAccent)
                .frame(width:35,height:35).background(Color.launcherAccent.opacity(0.1),in:RoundedRectangle(cornerRadius:10))
            VStack(alignment:.leading,spacing:5) {
                Text(flow.name).font(.headline).lineLimit(1)
                Text(flow.summary).font(.caption).lineLimit(3).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }.help(reason ?? flow.summary)
            Spacer(minLength:2)
            if recent {
                Button("另存") { center.edit(flow,duplicate:true) }
            } else {
                Button { center.run(flow) } label: { Image(systemName:"play.fill") }
                    .disabled(reason != nil || center.busy).help(reason ?? "运行选中项").accessibilityLabel("运行\(flow.name)")
                Menu {
                    Button("预览处理结果") { center.run(flow,preview:true) }.disabled(reason != nil || center.busy)
                    ScreenPin(model, "handoffFlow", flow.id, inMenu: true)
                    if !builtIn { Button("编辑…") { center.edit(flow,duplicate:false) } }
                    Button("复制并编辑…") { center.edit(flow,duplicate:true) }
                    if !builtIn { Button("删除…",role:.destructive) { removing = flow } }
                } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }.padding(12).launcherCard(radius: 13)
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(!recent && center.highlightedFlow == flow.id ? Color.launcherAccent : .clear))
    }
    private func failure(_ flow: HandoffFlow) -> String? {
        do { try flow.validate(center.selection); return nil } catch { return error.localizedDescription }
    }
}

private extension HandoffDestination {
    var icon: String {
        switch self {
        case .todo: "checklist"
        case .tray: "tray.and.arrow.down"
        case .note: "note.text"
        case .copy: "doc.on.doc"
        case .image: "pencil.tip.crop.circle"
        case .compare: "rectangle.split.2x1"
        case .text: "text.alignleft"
        case .pin: "pin"
        case .device: "paperplane"
        case .batch: "square.stack.3d.up"
        case .command: "terminal"
        case .files: "arrow.left.arrow.right"
        }
    }
}

struct HandoffTray: View {
    @ObservedObject var center: HandoffCenter
    let compact: Bool
    private var model: LauncherModel { center.model }
    @State private var clearing = false
    @State private var preview: HandoffItem?
    private var actions: [HandoffDestination] {
        let kinds = center.selection.map(\.kind)
        guard !kinds.isEmpty else { return [] }
        return [.compare,.pin,.text,.files,.batch,.note,.todo,.image,.command,.copy].filter { (try? $0.check(kinds)) != nil }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Button("粘贴",systemImage:"doc.on.clipboard") { center.paste() }
                Button("文件…",systemImage:"folder.badge.plus") { center.choose() }
                Menu {
                    if let image = model.studio.current {
                        Button("当前图片") { center.receive([.init(.image(image),"图片工具")],reveal:false) }
                    }
                    if !model.studio.transcript.isEmpty { take("识别结果",model.studio.transcript) }
                    if !model.dictation.text.isEmpty { take("语音转写",model.dictation.text) }
                    if !model.textTools.input.isEmpty { take("文本原文",model.textTools.input) }
                    if let output = model.textTools.output { take("文本处理结果",output) }
                    if !model.commands.outputText.isEmpty { take("命令输出",model.commands.outputText) }
                    Button("截图并加入…") { model.studio.capture(toHandoff:true) }
                    Button("从桌面接收拖放") { model.desktop.show(.handoff) }
                } label: { Image(systemName:"plus.circle") }.fixedSize().help("从其他功能收集")
                Spacer()
                if !compact {
                    Button("悬浮",systemImage:"pip.enter") { model.desktop.show(.handoff) }
                } else {
                    Menu("工作流") {
                        ForEach(center.flows) { flow in Button(flow.name) { center.run(flow) }.help(flow.summary) }
                        Divider()
                        Button("管理工作流…") { model.manage(.handoff); model.desktop.close(.handoff) }
                    }.fixedSize()
                }
            }.controlSize(.small)
            HStack {
                Text("已选 \(center.selection.count) / \(center.items.count)").font(.callout.monospacedDigit().weight(.medium))
                Spacer()
                Button(center.selected.count == center.items.count ? "取消全选" : "全选") {
                    center.selected = center.selected.count == center.items.count ? [] : Set(center.items.map(\.id))
                }
                Button("清空") { clearing = true }.disabled(center.busy)
            }.buttonStyle(.link).disabled(center.items.isEmpty)
            ZStack {
                RoundedRectangle(cornerRadius:12).fill(Color.launcherAccent.opacity(center.items.isEmpty ? 0.06 : 0.025))
                if center.items.isEmpty {
                    VStack(spacing:8) {
                        Image(systemName:"tray.and.arrow.down").font(.system(size:compact ? 22 : 35)).foregroundStyle(Color.launcherAccent)
                        Text("拖入文字、图片、文件或目录").font(.headline)
                        if !compact {
                            Text("从不同窗口分次收集，或在其他应用的「服务」中选择「加入 HappyLauncher 接力盘」。")
                                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal,24)
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing:6) {
                            ForEach(center.items) { item in row(item) }
                        }.padding(5)
                    }
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity).handoffDrop(center)
            if center.busy {
                HStack { ProgressView(value:center.progress); Button("停止") { center.cancel() }.controlSize(.small) }
            } else {
                HStack(spacing:7) {
                    if !center.selection.isEmpty && actions.isEmpty {
                        Button("汇总预览", systemImage:"doc.append") {
                            center.run(.init(name:"汇总预览",steps:[.init(op:.report)]))
                        }.buttonStyle(LauncherActionStyle())
                    } else if let first = actions.first {
                        Button { center.route(first) } label: { Label(first.rawValue,systemImage:first.icon) }
                            .buttonStyle(LauncherActionStyle())
                    }
                    Menu("更多") {
                        if center.selection.allSatisfy(\.kind.isFile) {
                            Button("读取为文字") { center.run(.init(name:"读取文件",steps:[.init(op:.read)],destination:.text)) }
                        }
                        if center.selection.allSatisfy(\.kind.isImage) {
                            Button("识字到接力盘") { center.run(.init(name:"图片识字",steps:[.init(op:.ocr)])) }
                        }
                        ForEach(actions,id:\.self) { target in
                            Button(target.rawValue,systemImage:target.icon) { center.route(target) }
                        }
                        Divider()
                        ForEach(center.flows) { flow in Button(flow.name) { center.run(flow) } }
                    }.fixedSize()
                    Spacer(minLength:0)
                    HandoffShare(center:center).frame(width:28,height:22).help("用系统分享菜单送到其他应用")
                    Button("发设备",systemImage:"paperplane") { center.route(.device) }
                }.controlSize(.small).disabled(center.selection.isEmpty)
            }
            Text(center.status.isEmpty ? "仅本次会话 · 拖动单项送到其他 App" : center.status)
                .font(.caption).foregroundStyle(.secondary).lineLimit(2).help(center.status)
        }
        .popover(item:$preview) { item in
            VStack(alignment:.leading,spacing:12) {
                Label(item.source,systemImage:"tray.full").font(.headline)
                switch item.content {
                case .text(let text):
                    ScrollView { Text(text).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                        .frame(width:340,height:205)
                case .image(let image):
                    Image(decorative:image.cg,scale:1).resizable().scaledToFit().frame(width:340,height:205)
                case .file(let ref):
                    Text((try? ref.resolvedURL().path) ?? "引用失效，请在更多菜单中重新绑定。")
                        .textSelection(.enabled).frame(width:300,alignment:.leading)
                }
            }.padding(16).launcherPresentation()
        }
        .confirmationDialog("清空本次接力盘？原始文件会保留。",isPresented:$clearing) {
            Button("清空接力盘",role:.destructive) { center.clear() }
        }
    }
    private func take(_ title: String, _ text: String) -> some View {
        Button(title) { center.receive([.init(.text(text),title)],reveal:false) }
    }
    private func row(_ item: HandoffItem) -> some View {
        let selected = center.selected.contains(item.id)
        return HStack(spacing:9) {
            Button { center.toggle(item.id) } label: {
                Image(systemName:selected ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(selected ? Color.launcherAccent : Color.secondary)
            }.accessibilityLabel("选择\(item.label)")
            HStack(spacing:9) {
                if case .image(let image) = item.content {
                    Image(decorative:image.cg,scale:1).resizable().scaledToFit().frame(width:40,height:36)
                } else {
                    Image(systemName:item.kind == .text ? "text.alignleft" : item.kind.isImage ? "photo" : "doc")
                        .font(.title2).frame(width:35,height:36).foregroundStyle(Color.launcherAccent)
                }
                VStack(alignment:.leading,spacing:4) {
                    Text(item.label).font(.callout.weight(.medium)).lineLimit(1)
                    Text("\(item.source) · \(item.detail)").lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength:0)
            }.contentShape(Rectangle()).onTapGesture { center.toggle(item.id) }
                .onDrag { item.provider() }.help(item.detail)
            Button { preview = item } label: { Image(systemName:"eye").foregroundStyle(.secondary) }.help("预览此项")
            Menu {
                Button("仅选择此项") { center.selected = [item.id] }
                Button("上移") { center.move(item,by:-1) }
                Button("下移") { center.move(item,by:1) }
                if item.kind.isFile {
                    Button("重新绑定文件…") { center.rebind(item) }
                    Button("在 Finder 中显示") {
                        do { NSWorkspace.shared.activateFileViewerSelecting([try item.file()]) }
                        catch { center.status = error.localizedDescription }
                    }
                }
                Button("移除") { center.remove(item) }
            } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }.buttonStyle(.plain).padding(9).background(selected ? Color.launcherAccent.opacity(0.095) : Color.primary.opacity(0.035),in:RoundedRectangle(cornerRadius:10))
    }
}

private struct HandoffSend: View {
    @ObservedObject var center: HandoffCenter
    @ObservedObject var devices: DeviceController
    let draft: HandoffDraft
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Label("交给另一台设备",systemImage:"paperplane").font(.title2.bold())
            Text("共 \(draft.items.count) 项 · 文字转 TXT，图片转 PNG，文件按原件传输。选择设备后还需核对清单并确认发送。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ScrollView {
                VStack(alignment:.leading,spacing:9) {
                    ForEach(draft.items) { item in
                        Text(item.label).lineLimit(1)
                        Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:150)
            Divider()
            ForEach(devices.devices.filter(\.trusted)) { device in
                Button { center.prepare(draft,to:device.id) } label: {
                    HStack {
                        Label(device.name,systemImage:"desktopcomputer")
                        Spacer()
                        Text(devices.connected.contains(device.id) ? "已连接" : "需要连接")
                        Image(systemName:"chevron.right")
                    }.padding(6)
                }.disabled(center.busy || !devices.enabled)
            }
            Text(center.status).font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("取消") { center.draft = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("管理设备与配对…") {
                    center.draft = nil; devices.page = "附近设备"; center.model.manage(.devices)
                }
            }.disabled(center.busy)
        }.padding(24).frame(width:490).interactiveDismissDisabled(center.busy)
    }
}


private struct HandoffShortcut: View {
    @ObservedObject var key: GlobalHotKey
    @State private var showing = false
    var body: some View {
        Button(key.handoffError.isEmpty ? key.handoffChoice.title : "快捷键冲突",systemImage:"keyboard") { showing.toggle() }
            .controlSize(.small).help("设置接力盘快捷键")
            .popover(isPresented:$showing) { DictationShortcutControl(hotKey:key,handoff:true).padding().frame(width:470).launcherPresentation() }
    }
}

private struct HandoffShare: NSViewRepresentable {
    @ObservedObject var center: HandoffCenter
    func makeCoordinator() -> Coordinator { Coordinator(center) }
    func makeNSView(context:Context) -> NSButton {
        let button = NSButton(image:NSImage(systemSymbolName:"square.and.arrow.up",accessibilityDescription:"系统分享")!,
                              target:context.coordinator,action:#selector(Coordinator.share(_:)))
        button.bezelStyle = .accessoryBarAction
        return button
    }
    func updateNSView(_ nsView:NSButton, context:Context) {
        nsView.isEnabled = !center.selection.isEmpty && !center.busy
    }
    @MainActor final class Coordinator: NSObject {
        let center: HandoffCenter
        init(_ center:HandoffCenter) { self.center = center }
        @objc func share(_ sender:NSButton) {
            do {
                let values: [Any] = try center.selection.map { item in
                    switch item.content {
                    case .text(let value): return value as NSString
                    case .image(let image): return NSImage(cgImage:image.cg,size:image.size)
                    case .file: return try item.file() as NSURL
                    }
                }
                guard !values.isEmpty else { return }
                NSSharingServicePicker(items:values).show(relativeTo:sender.bounds,of:sender,preferredEdge:.minY)
            } catch { center.status = error.localizedDescription }
        }
    }
}
