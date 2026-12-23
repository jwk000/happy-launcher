import SwiftUI

struct HandoffEditor: View {
    @ObservedObject var center: HandoffCenter
    @State var flow: HandoffFlow
    @State private var errorText = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("编辑工作流",systemImage:"arrow.triangle.branch").font(.title2.bold())
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try center.save(flow); dismiss() } catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(LauncherActionStyle())
            }
            VoiceTextField("名称",text:$flow.name).font(.headline)
            Label("输入 · 运行时勾选的内容，按接力盘顺序传递",systemImage:"tray.full").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach($flow.steps) { $step in
                        VStack(alignment:.leading,spacing:9) {
                            HStack {
                                Image(systemName:"arrow.down.circle.fill").foregroundStyle(Color.launcherAccent)
                                Text(step.op.rawValue).font(.headline)
                                Spacer()
                                Button { move(step.id,-1) } label: { Image(systemName:"arrow.up") }
                                Button { move(step.id,1) } label: { Image(systemName:"arrow.down") }
                                Button { let id = step.id; flow.steps.removeAll { $0.id == id } } label: { Image(systemName:"xmark") }
                            }.buttonStyle(.borderless)
                            if step.op == .text {
                                Picker("处理规则",selection:$step.rule) {
                                    ForEach(TextOperation.allCases,id:\.self) { Text($0.rawValue) }
                                }
                                if step.rule.replaces {
                                    HStack {
                                        VoiceTextField("查找",text:$step.pattern)
                                        VoiceTextField("替换为",text:$step.replacement)
                                        Toggle("忽略大小写",isOn:$step.ignoreCase)
                                    }
                                }
                            } else if step.op == .resize {
                                TextField("最长边",value:$step.edge,format:.number)
                            } else if step.op == .report {
                                Text("合并来源与正文，内存图片先识字，文件仅列本机路径。").font(.caption)
                            }
                        }.padding(12).launcherCard(radius: 12)
                    }
                    Menu("添加处理步骤") {
                        ForEach(HandoffOp.allCases,id:\.self) { op in
                            Button(op.rawValue) { flow.steps.append(.init(op:op)) }
                        }
                    }.fixedSize().disabled(flow.steps.count >= 16)
                }.padding(3)
            }
            Picker("最后送到",selection:$flow.destination) {
                ForEach(HandoffDestination.allCases,id:\.self) { Text($0.rawValue) }
            }
            Text(errorText.isEmpty ? validation : errorText).font(.callout).lineLimit(3).foregroundStyle(.secondary)
            HStack {
                Text("预览仅将处理结果放回接力盘。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("试跑预览") { center.run(flow,preview:true); dismiss() }
                    .disabled(flow.steps.isEmpty || center.busy || (try? flow.validate(center.selection)) == nil)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width:560,height:570).launcherPresentation()
    }
    private var validation: String {
        do { try flow.validate(center.selection); return "当前选中 \(center.selection.count) 项 · 输入类型匹配" }
        catch { return "当前选区 · " + error.localizedDescription }
    }
    private func move(_ id: UUID, _ offset: Int) {
        guard let i = flow.steps.firstIndex(where: { $0.id == id }), flow.steps.indices.contains(i+offset) else { return }
        flow.steps.swapAt(i,i+offset)
    }
}

struct HandoffCard: View {
    @ObservedObject var center: HandoffCenter
    let card: CardPlacement
    var body: some View {
        if card.kind == "handoff" {
            VStack(alignment:.leading,spacing:8) {
                Text("已选 \(center.selection.count) / \(center.items.count) · 可直接拖入").font(.callout)
                HStack {
                    Button("粘贴") { center.paste() }
                    Button("展开接力盘") { center.model.desktop.show(.handoff) }
                }
                if card.size.showsDetails { Text(center.status).lineLimit(1).font(.caption) }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).handoffDrop(center)
        } else if let flow = center.flows.first(where: { $0.id == card.sourceID }) {
            VStack(alignment:.leading,spacing:8) {
                Text(flow.summary).font(.caption).lineLimit(2)
                Button("运行所选 · \(center.selection.count)") { center.shortcut(flow) }.disabled(center.busy)
                if card.size.showsDetails { Text("拖入即可运行").font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).handoffDrop(center,flow:flow)
        } else { Text("本机未找到该工作流").font(.caption) }
    }
}

struct HandoffDock: View {
    @ObservedObject var center: HandoffCenter
    var body: some View {
        HStack(spacing:14) {
            Label("接力盘",systemImage:"tray.full").font(.headline)
            Text(center.items.isEmpty ? "拖入文字、图片或文件" : "已选 \(center.selection.count) / \(center.items.count)")
                .foregroundStyle(.secondary)
            Button("粘贴") { center.paste() }
            Menu("工作流") { ForEach(center.flows) { flow in Button(flow.name) { center.shortcut(flow) } } }
                .fixedSize()
            Button("悬浮") { center.model.desktop.show(.handoff) }
            Button("展开") { center.model.manage(.handoff) }
        }.controlSize(.small).padding(.horizontal,18).padding(.vertical,11)
            .background(Color.launcherPanel, in: Capsule()).overlay(Capsule().strokeBorder(Color.launcherLine).allowsHitTesting(false)).handoffDrop(center).padding(.bottom,18)
    }
}
