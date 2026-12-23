import SwiftUI

struct MonthView: View {
    @ObservedObject var planner: DayPlanner
    static func days(_ day: Date, cal: Calendar = .current) -> [Date] {
        guard let first = cal.dateInterval(of:.month,for:day)?.start else { return [] }
        let shift = (cal.component(.weekday,from:first)+5)%7
        return (0..<42).compactMap { cal.date(byAdding:.day,value:$0-shift,to:first) }
    }
    var body: some View {
        let cal = Calendar.current
        VStack(spacing:6) {
            HStack {
                Button { move(-1) } label: { Image(systemName:"chevron.left") }
                Text(planner.date.formatted(.dateTime.year().month(.wide))).font(.headline)
                Button { move(1) } label: { Image(systemName:"chevron.right") }
                Spacer()
                Button("今天") { planner.date = Date() }
                Button(planner.showApple ? "隐藏系统日历" : "显示系统日历…") { planner.toggleCalendar() }
            }.controlSize(.small)
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:5),count:7),spacing:4) {
                ForEach(["一","二","三","四","五","六","日"],id:\.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                ForEach(Self.days(planner.date),id:\.self) { day in
                    let chosen = cal.isDate(day,inSameDayAs:planner.date)
                    let weekend = cal.isDateInWeekend(day)
                    Button { planner.date = day } label: {
                        VStack(spacing:2) {
                            Text("\(cal.component(.day,from:day))").fontWeight(cal.isDateInToday(day) ? .heavy : .medium)
                            HStack(spacing:3) {
                                if !planner.forDay(day).isEmpty { Circle().fill(chosen ? Color.onLauncherAccent : .orange).frame(width:5,height:5) }
                                if !planner.eventsOn(day).isEmpty { Circle().fill(chosen ? Color.onLauncherAccent : Color.launcherAccent).frame(width:5,height:5) }
                            }.frame(height:5)
                        }.frame(maxWidth:.infinity).frame(height:29)
                            .foregroundStyle(chosen ? Color.onLauncherAccent : cal.isDateInToday(day) ? Color.launcherAccent : Color.primary)
                            .background(chosen ? Color.launcherAccent : Color.primary.opacity(weekend ? 0.06:0.02),in:RoundedRectangle(cornerRadius:7))
                            .opacity(cal.isDate(day,equalTo:planner.date,toGranularity:.month) ? 1:0.4)
                    }.buttonStyle(.plain)
                }
            }
        }.padding(10).launcherCard(radius: 14)
    }
    private func move(_ amount:Int) {
        planner.date = Calendar.current.date(byAdding:.month,value:amount,to:planner.date) ?? planner.date
    }
}

struct PlanEditor: View {
    @ObservedObject var planner: DayPlanner
    @State var value: PlanItem
    var onSaved: (() -> Void)?
    @State private var saveError = ""
    @FocusState private var editingTitle: Bool
    @Environment(\.dismiss) private var dismiss
    private var model: LauncherModel { planner.model }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Picker("类型",selection:$value.event) { Text("待办").tag(false); Text("日程").tag(true) }
                    .labelsHidden().pickerStyle(.segmented).frame(width:160)
                    .onChange(of:value.event) { _,event in if event && value.due == nil { value.due = Date().addingTimeInterval(3600) } }
                Spacer()
                Toggle("重要",isOn:$value.priority)
            }
            VoiceTextField("要做什么？",text:$value.title).font(.title3).focused($editingTitle)
                .onAppear { editingTitle = value.title.isEmpty }
            VoiceTextField("备注或下一步",text:$value.memo,axis:.vertical).lineLimit(2...4)
            HStack {
                Toggle(value.event ? "开始" : "截止",isOn:Binding(get:{value.due != nil},set:{ active in
                    value.due = active ? Date().addingTimeInterval(3600) : nil
                })).disabled(value.event)
                if let due = value.due {
                    DatePicker("",selection:Binding(get:{value.due ?? due},set:{ date in
                        if let alert = value.alert { value.alert = alert.addingTimeInterval(date.timeIntervalSince(due)) }
                        value.due = date
                    })).labelsHidden()
                    Picker("重复",selection:$value.repeatMode) {
                        ForEach(PlanRepeat.allCases,id:\.self) { Text($0.rawValue) }
                    }.frame(width:138)
                }
            }
            if value.event { Stepper("时长 \(value.minutes) 分钟",value:$value.minutes,in:5...1440,step:5) }
            HStack {
                Toggle("提醒",isOn:Binding(get:{value.alert != nil},set:{ active in
                    value.alert = active ? value.due ?? Date().addingTimeInterval(600) : nil
                    value.snooze = nil; value.acknowledged = false
                }))
                if let time = value.alert {
                    DatePicker("",selection:Binding(get:{value.alert ?? time},set:{value.alert = $0})).labelsHidden()
                }
                Menu("快速设置") {
                    ForEach([5,10,30,60],id:\.self) { m in Button("\(m) 分钟后") { value.alert = Date().addingTimeInterval(Double(m*60)) } }
                    if let due = value.due {
                        Button("准时") { value.alert = due }
                        Button("提前 10 分钟") { value.alert = due.addingTimeInterval(-600) }
                    }
                }.fixedSize()
            }
            if let time = value.snooze {
                HStack { Text("下次提醒 · " + time.formatted()); Button("取消稍后提醒") { value.snooze = nil; value.acknowledged = true } }
            }
            Picker("继续现场",selection:$value.scene) {
                Text("不关联").tag(String?.none)
                ForEach(model.desk.scenes) { Text($0.name).tag(Optional($0.id.uuidString)) }
            }
            Picker("下次从启动器打开时提醒",selection:$value.project) {
                Text("不关联项目").tag(String?.none)
                ForEach(model.projects.entries) { Text($0.title).tag(Optional($0.id)) }
            }
            if value.repeatMode != .none { Text("完成本次后按截止或开始时间创建下一次。").font(.caption).foregroundStyle(.secondary) }
            HStack {
                if saveError.isEmpty { Text("存储在本机").foregroundStyle(.secondary) }
                else { Text(saveError).foregroundStyle(.red) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard planner.save(value) else { saveError = planner.notice; return }
                    onSaved?()
                    dismiss()
                }
                    .disabled(value.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !planner.writable)
                    .keyboardShortcut(.defaultAction).buttonStyle(LauncherActionStyle())
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width:535)
    }
}

struct JournalWorkspace: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var planner: DayPlanner
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                ToolNavigation(model: model, family: .voice)
                Spacer()
                Button("日程与专注", systemImage: "calendar") { model.manage(.planner) }
                ScreenPin(model, "journal", "tool")
            }
            VoiceList(planner: planner, journal: planner.voice, session: model.dictation)
            if !planner.notice.isEmpty { Text(planner.notice).font(.callout).foregroundStyle(.secondary) }
        }.padding(24)
        .sheet(item: $planner.editor) { value in
            PlanEditor(planner: planner, value: value).launcherPresentation()
        }
    }
}

struct VoiceList: View {
    @ObservedObject var planner: DayPlanner
    @ObservedObject var journal: VoiceJournal
    @ObservedObject var session: Dictation
    @State private var query = ""
    private var results: [VoiceEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? planner.book.voices : planner.book.voices.filter {
            $0.title.localizedStandardContains(term) || $0.text.localizedStandardContains(term)
        }
    }
    @State private var sending: VoiceEntry?
    @State private var deleting: VoiceEntry?
    @State private var editing: VoiceEntry?
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("本地语音记录 · \(planner.book.voices.count)").font(.headline)
                Spacer()
                ListFilter("搜索标题或转写文字", text: $query, voice: false).frame(width: 236)
            }
            Text("单次最多 30 分钟，停止后保存在本机。选择「转写」并确认后，才会上传该条录音。")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            HStack {
                VoiceControls(showLink: false, journal:journal)
                Spacer()
                Button("打开听写浮窗") { planner.model.presentDictation?() }.disabled(journal.recording)
                if !session.text.isEmpty { Button("保存转写文字") { journal.importText(session.text) } }
            }.controlSize(.small)
            if !journal.message.isEmpty {
                Text(journal.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ScrollView {
                LazyVStack(spacing:9) {
                    ForEach(results) { item in
                        VStack(alignment:.leading,spacing:9) {
                            HStack {
                                Text(item.title).font(.headline).lineLimit(1); Spacer()
                                Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            }
                            if !item.text.isEmpty && item.text != item.title { Text(item.text).lineLimit(4).textSelection(.enabled) }
                            HStack {
                                if item.audio {
                                    Button(journal.playing == item.id ? "停止" : "播放 \(item.seconds)s") { journal.play(item.id) }.disabled(journal.recording)
                                }
                                if item.audio {
                                    if journal.transcribing == item.id {
                                        Button("取消转写") { journal.cancelTranscription() }
                                    } else {
                                        Button("转写…") { sending = item }.disabled(journal.transcribing != nil)
                                    }
                                }
                                Button("编辑") { editing = item }.disabled(journal.transcribing == item.id)
                                Button("转待办") { planner.editor = PlanItem(title:item.title,memo:item.text,voice:item.id.uuidString) }
                                Button("接力") {
                                    if item.audio { journal.share(item) }
                                    else { planner.model.handoff.addText(item.text,source:item.title) }
                                }
                                if !item.text.isEmpty {
                                    Button("存便签") {
                                        let id = planner.model.store.createNote(title:item.title,text:item.text)
                                        planner.model.manage(.notes,objectID:id)
                                    }.disabled(!planner.writable)
                                }
                                Spacer()
                                Button(role:.destructive) { deleting = item } label: { Image(systemName:"trash") }
                            }.controlSize(.small)
                        }.padding(14).launcherCard(radius: 13)
                    }
                }
            }.overlay {
                if planner.book.voices.isEmpty {
                    ContentUnavailableView("暂无语音记录", systemImage: "waveform",
                                           description: Text("录下想法，为记录添加文字并转成待办。"))
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
        }.sheet(item:$editing) { item in VoiceEditor(planner:planner,value:item).launcherPresentation() }
            .confirmationDialog("上传这条录音给 Codex 转写？",isPresented:Binding(get:{sending != nil},set:{if !$0 {sending=nil}}),titleVisibility:.visible,presenting:sending) { item in
                Button("确认上传并转写") { journal.transcribe(item) }
            } message: { item in
                Text("「" + item.title + "」的文字会追加到原记录。原录音保留在本机。")
            }
            .confirmationDialog("删除这条记录和对应的本地录音？",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting=nil}}),presenting:deleting) { item in
                Button("删除",role:.destructive) { journal.remove(item) }
            }
    }
}

private struct VoiceEditor: View {
    @ObservedObject var planner: DayPlanner
    @State var value: VoiceEntry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack {
            VoiceTextField("记录名称",text:$value.title)
            VoiceTextEditor(text:$value.text).frame(height:180).padding(6).launcherCard(radius: 8)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    if planner.change({ b in if let i = b.voices.firstIndex(where:{$0.id == value.id}) { b.voices[i] = value } }) { dismiss() }
                }.disabled(value.title.isEmpty)
            }
        }.padding().frame(width:440)
    }
}
