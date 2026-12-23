import SwiftUI

struct LeStepView:View {
    @Binding var step:LeStep
    @ObservedObject var center:XiaoLe
    var body: some View {
        VStack(alignment:.leading,spacing:11) {
            HStack {
                Image(systemName:step.verb.icon).foregroundStyle(Color.launcherAccent)
                Text(step.verb.rawValue).font(.headline)
                Spacer()
                if center.steps.count > 1 && (step.scheduledTask != nil || center.fromModel) {
                    Button("移除此步") {
                        let id = step.id
                        if let i = center.steps.firstIndex(where:{$0.id == id}),i+1<center.steps.count,center.steps[i+1].linkNewTask {
                            center.steps[i+1].linkNewTask = false; center.steps[i+1].title = "自由专注"
                        }
                        center.steps.removeAll{$0.id == id}
                    }.buttonStyle(.link)
                }
                if step.verb == .flow,let flow = step.flow { Text("\(flow.steps.count) 个处理步骤").foregroundStyle(.secondary).font(.caption) }
            }
            if step.verb == .remember && step.minutes > 0 {
                Stepper("每轮专注 \(step.minutes) 分钟",value:$step.minutes,in:1...180)
            } else if step.titleEditable {
                VoiceTextField(step.verb == .note ? "正文" : "名称",text:$step.title,axis:.vertical).lineLimit(1...5)
            } else if !step.title.isEmpty && step.choices.isEmpty { Text(step.title).fontWeight(.medium) }
            if !step.choices.isEmpty {
                Picker("目标",selection:$step.target) {
                    Text("请选择…").tag("")
                    ForEach(step.choices) { option in
                        Text(option.title+(option.hint.isEmpty ? "" : " · "+option.hint)).tag(option.id)
                    }
                }
                if let chosen = step.chosen,!chosen.hint.isEmpty { Text(chosen.hint).font(.caption).textSelection(.enabled).lineLimit(3) }
            }
            if step.verb == .saveScene {
                VoiceTextField("下次从哪里继续",text:$step.details)
                Picker("关联工程",selection:$step.project) {
                    Text("不关联").tag(String?.none)
                    ForEach(center.model.projects.entries) { entry in Text(entry.title).tag(Optional(entry.id)) }
                }
                Text("当前工作空间 · \(center.model.desk.chosen.count) 个已选应用窗口 · 可见浮动便签位置").font(.callout).foregroundStyle(.secondary)
                Toggle("随现场保存接力盘所选 \(center.snapshot.items.count) 项",isOn:$step.includeMaterials)
                    .disabled(center.snapshot.items.isEmpty)
                if step.includeMaterials { inputs }
            } else if !step.details.isEmpty { Text(step.details).font(.callout).foregroundStyle(.secondary) }
            if [.task,.event,.saveScene,.reschedule].contains(step.verb) {
                HStack {
                    Toggle("定时提醒",isOn:Binding(get:{step.when != nil},set:{ enabled in step.when = enabled ? Date().addingTimeInterval(3600) : nil }))
                        .disabled([.event,.reschedule].contains(step.verb))
                    if let when = step.when {
                        DatePicker("",selection:Binding(get:{step.when ?? when},set:{step.when = $0})).labelsHidden()
                    }
                }
                if [.task,.event].contains(step.verb) {
                    HStack {
                        Toggle("重要",isOn:$step.priority)
                        if step.when != nil { Picker("重复",selection:$step.repeatMode) {
                            ForEach(PlanRepeat.allCases,id:\.self) { Text($0.rawValue) }
                        }.fixedSize() }
                    }
                }
            }
            if [.start,.rest,.event].contains(step.verb) {
                Stepper("\(step.minutes) 分钟",value:$step.minutes,in:1...(step.verb == .event ? 1440 : 180)).fixedSize()
                if step.verb == .event { Stepper("提前 \(step.lead) 分钟提醒",value:$step.lead,in:0...1440).fixedSize() }
                if step.verb == .start { Toggle("本轮专注延后普通提醒",isOn:$step.quiet) }
            }
            if step.verb == .flow || step.verb == .extract {
                    Picker("输入",selection:Binding(get:{step.source},set:{center.inputChange($0)})) {
                        ForEach(LeSource.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                    }
                    if step.source == .capture { Text("确认后再框选截图。").font(.caption) }
                    else { inputs }
            }
            if let flow = step.flow {
                ForEach(Array(flow.steps.enumerated()),id:\.element.id) { index,operation in
                    HStack {
                        Text("\(index+1)").font(.caption.monospacedDigit()).foregroundStyle(Color.launcherAccent)
                            .frame(width:22,height:22).background(Color.launcherAccent.opacity(0.13),in:Circle())
                        Text(operation.title)
                        Spacer()
                        if operation.rule.replaces { Text(operation.pattern + " → " + operation.replacement).lineLimit(1) }
                    }
                }
                Picker("交给",selection:Binding(get:{step.flow?.destination ?? .tray},set:{step.flow?.destination = $0})) {
                    ForEach(HandoffDestination.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                }
                if [.device,.batch,.command].contains(flow.destination) {
                    Text("仅准备材料，后续在对应页面选择目标并确认。").font(.callout).foregroundStyle(.orange)
                }
            }
            if let warning = center.validation(step),!step.ambiguous {
                Text(warning).font(.callout).foregroundStyle(.orange)
                if step.verb == .layout { Button("去选择窗口") { center.model.desk.tab = 1; center.model.manage(.desk) } }
                if step.verb == .flow { Button("查看接力盘") { center.model.desktop.show(.handoff) } }
            }
        }
        .disabled(center.busy).textFieldStyle(.roundedBorder).padding(15)
        .frame(maxWidth:.infinity,alignment:.leading)
        .launcherCard(radius: 14)
    }
    private var inputs:some View {
        VStack(alignment:.leading,spacing:5) {
            DisclosureGroup("核对材料 · \(center.snapshot.items.count) 项") {
                ForEach(center.snapshot.items) { item in
                    Text(item.kind.isFile ? item.detail : item.label).font(.caption).lineLimit(3).textSelection(.enabled)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
            }.font(.callout)
        }
    }
}
