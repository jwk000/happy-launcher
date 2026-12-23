import SwiftUI

struct DayView: View {
    @ObservedObject var planner: DayPlanner
    @State private var quick = ""
    @State private var query = ""
    @State private var includeDone = false
    @State private var remove: PlanItem?
    @State private var preferences = false
    private var model: LauncherModel { planner.model }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            ToolsHeading(model:model,section:.planner,subtitle:"安排今天，接着上次的工作。选择一项待办即可开始专注。")
            HStack {
                Picker("视图",selection:$planner.page) {
                    ForEach(DayPage.allCases.filter { $0 != .voice },id:\.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:320)
                Button("语音记录", systemImage: "waveform") { model.manage(.journal) }
                Spacer()
                Button("提醒设置",systemImage:"bell") { preferences.toggle() }
                    .popover(isPresented:$preferences) { settings.launcherPresentation() }
                Button("新建日程") { planner.create(event:true,on:planner.page == .calendar ? planner.date : nil) }
                Button("待办",systemImage:"plus") { planner.create(on:planner.page == .calendar ? planner.date : nil) }
                    .buttonStyle(LauncherActionStyle())
            }
            HStack(alignment:.top,spacing:18) {
                VStack(alignment:.leading,spacing:11) {
                    if planner.page == .calendar { MonthView(planner:planner) }
                    else if planner.page == .today { todayHeader }
                    else { ListFilter("搜索标题或备注", text: $query) }
                    HStack {
                        Text(planner.page == .calendar ? planner.date.formatted(date:.abbreviated,time:.omitted) : "计划清单").font(.headline)
                        Spacer()
                        Toggle("显示已完成",isOn:$includeDone).toggleStyle(.checkbox)
                    }
                    agenda
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                ScrollView {
                    VStack(alignment:.leading,spacing:14) {
                        FocusControls(planner:planner)
                        let logs = planner.book.log.filter { Calendar.current.isDateInToday($0.date) }
                        HStack {
                            Label("今日专注",systemImage:"chart.bar.fill")
                            Spacer()
                            Text("\(logs.count) 轮 · \(logs.reduce(0){$0+$1.seconds}/60) 分钟").bold().monospacedDigit()
                        }
                        if !planner.due.isEmpty {
                            Text("小乐提醒 · \(planner.due.count)").font(.headline)
                            ForEach(planner.due) { value in
                                VStack(alignment:.leading,spacing:6) {
                                    Text(value.title).lineLimit(2)
                                    HStack {
                                        Button("继续") { planner.resume(value) }
                                        Button("稍后 10 分钟") { planner.respond(value.id,minutes:10) }
                                        Button("忽略") { planner.respond(value.id) }
                                    }.controlSize(.small)
                                }
                            }
                        }
                        Divider()
                        HStack {
                            Label("最近现场",systemImage:"rectangle.3.group").font(.headline)
                            Spacer()
                            Button("管理") { model.manage(.desk) }.buttonStyle(.link)
                        }
                        if model.desk.scenes.isEmpty { Text("保存一个现场，下次从这里继续。").foregroundStyle(.secondary) }
                        ForEach(model.desk.scenes.prefix(3)) { scene in
                            Button { model.desk.review(scene.id.uuidString) } label: {
                                VStack(alignment:.leading,spacing:4) {
                                    Text(scene.name).bold().lineLimit(1)
                                    Text(scene.next.isEmpty ? scene.saved.formatted() : scene.next).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                                }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
                                    .background(Color.launcherAccent.opacity(0.08),in:RoundedRectangle(cornerRadius:10))
                            }.buttonStyle(.plain)
                        }
                        if !planner.book.log.isEmpty {
                            Text("专注记录").font(.headline)
                            ForEach(planner.book.log.prefix(8)) { log in
                                HStack {
                                    Text(log.title).lineLimit(1); Spacer()
                                    Text("\(log.seconds/60) 分 \(log.seconds%60) 秒").foregroundStyle(.secondary)
                                }.font(.caption).help(log.date.formatted())
                            }
                        }
                    }.padding(.horizontal,2)
                }.frame(width:275)
            }
            if !planner.notice.isEmpty { Text(planner.notice).foregroundStyle(.secondary).lineLimit(2).font(.callout) }
        }.padding(24)
        .sheet(item:$planner.editor) { value in PlanEditor(planner:planner,value:value).launcherPresentation() }
        .confirmationDialog("删除这条安排？",isPresented:Binding(get:{remove != nil},set:{if !$0 {remove=nil}}),presenting:remove) { value in
            Button("删除「\(value.title)」",role:.destructive) { planner.delete(value.id) }
        }
        .onChange(of:planner.page) { _,_ in planner.loadCalendar() }
        .onChange(of:planner.date) { _,_ in planner.loadCalendar() }
        .onChange(of:planner.highlighted,initial:true) { _,id in
            if let id { query = ""; includeDone = planner.item(id)?.done == true }
        }
    }
    private var settings: some View {
        VStack(alignment:.leading,spacing:13) {
            Text("小乐提醒").font(.headline)
            Toggle("专注期间延后普通提醒",isOn:Binding(get:{planner.book.gentle},set:{ enabled in
                planner.change { $0.gentle = enabled }; planner.tick()
            }))
            Text("重要待办和日程仍按时提醒。小乐在应用运行时提示，稍后提醒不会完成任务。")
            Toggle("同时安排 macOS 通知",isOn:Binding(get:{planner.book.notify},set:{ planner.setAlerts($0) }))
            Text("允许后会将最近 60 条定时提醒的标题和时间交给系统，包括退出期间。")
            Text(planner.notificationStatus).foregroundStyle(.secondary)
            Divider()
            Button(planner.showApple ? "停止显示系统日历" : "本次会话显示系统日历…") { planner.toggleCalendar() }
            Text("需要系统日历访问权限，仅在本机读取并显示。本工具创建的待办与日程单独保存在本机。")
        }.font(.callout).padding(20).frame(width:330).fixedSize(horizontal:false,vertical:true)
    }
    private var todayHeader: some View {
        let list = planner.today(Date())
        return VStack(alignment:.leading,spacing:13) {
            HStack {
                Text(Date().formatted(.dateTime.month(.wide).day().weekday(.wide))).font(.title2.bold())
                Spacer()
                Text("已完成 \(list.filter(\.done).count) / \(list.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value:Double(list.filter(\.done).count),total:Double(max(1,list.count)))
            HStack {
                VoiceTextField("快速记一件事，回车添加",text:$quick).textFieldStyle(.roundedBorder).onSubmit { add(nil) }
                Menu("提醒") {
                    ForEach([10,30,60],id:\.self) { n in Button("\(n) 分钟后") { add(n) } }
                }.fixedSize().disabled(quick.isEmpty)
                Button("添加") { add(nil) }.disabled(quick.isEmpty)
            }
        }.padding(15).background(Color.launcherAccent.opacity(0.07),in:RoundedRectangle(cornerRadius:15))
    }
    private func add(_ minutes:Int?) {
        let date = minutes.map { Date().addingTimeInterval(Double($0*60)) }
        if planner.save(PlanItem(title:quick,due:date,alert:date)) { quick = "" }
    }
    private var rows: [PlanItem] {
        let list = planner.page == .today ? planner.today(Date()) : planner.page == .calendar ? planner.forDay(planner.date) : planner.ordered
        return list.filter { p in
            (includeDone || !p.done) && (planner.page != .all || query.isEmpty || (p.title+p.memo).localizedCaseInsensitiveContains(query))
        }
    }
    private var agenda: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:8) {
                    let external = planner.page == .all ? [] : planner.eventsOn(planner.page == .calendar ? planner.date : Date())
                    ForEach(external) { event in
                        HStack {
                            Image(systemName:"calendar").foregroundStyle(Color.launcherAccent)
                            Text(event.title).lineLimit(1); Spacer()
                            Text(event.allDay ? "全天" : event.start.formatted(date:.omitted,time:.shortened) + " – " + event.end.formatted(date:.omitted,time:.shortened))
                        }.padding(10).background(Color.launcherAccent.opacity(0.08),in:RoundedRectangle(cornerRadius:11))
                    }
                    if rows.isEmpty && external.isEmpty {
                        Label("暂无安排",systemImage:"checkmark.circle").foregroundStyle(.secondary).padding()
                    }
                    ForEach(rows) { item in row(item).id(item.id) }
                }
            }.onChange(of:planner.highlighted,initial:true) { _,id in if let id { proxy.scrollTo(id,anchor:.center) } }
        }
    }
    private func row(_ item: PlanItem) -> some View {
        HStack(spacing:12) {
            Button { planner.toggle(item.id) } label: {
                Image(systemName:item.done ? "checkmark.circle.fill" : "circle").font(.title2)
                    .foregroundStyle(item.done ? Color.launcherAccent : Color.secondary)
            }.buttonStyle(.plain).help(item.done ? "重新打开" : "标记完成")
            VStack(alignment:.leading,spacing:5) {
                HStack(spacing:5) {
                    if item.priority { Image(systemName:"flag.fill").foregroundStyle(.orange) }
                    if item.event { Image(systemName:"calendar").foregroundStyle(Color.launcherAccent) }
                    Text(item.title).font(.headline).lineLimit(2).strikethrough(item.done)
                }
                if !item.memo.isEmpty { Text(item.memo).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                HStack(spacing:6) {
                    if let date = item.due {
                        Text(date.formatted(date:.abbreviated,time:.shortened) + (item.event ? " – " + date.addingTimeInterval(Double(item.minutes*60)).formatted(date:.omitted,time:.shortened) : ""))
                            .foregroundStyle(!item.done && date < Date() ? Color.orange : Color.secondary)
                    }
                    if let fire = item.fire { Image(systemName:"bell.fill").help(fire.formatted()) }
                    if item.project != nil { Image(systemName:"folder") }
                    if item.voice != nil { Image(systemName:"mic") }
                    if item.repeatMode != .none { Text(item.repeatMode.rawValue) }
                }.font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle()).onTapGesture { planner.editor = item }
            if let id = item.scene,model.desk.scene(id) != nil {
                Button { model.desk.review(id) } label: { Image(systemName:"rectangle.3.group") }.help("预览并恢复现场")
            }
            if !item.done {
                Button { planner.focusItem = item.id; planner.beginFocus(minutes:planner.focusMinutes,itemID:item.id) }
                    label: { Image(systemName:"timer") }.help("开始专注").disabled(planner.book.focus != nil)
            }
            Menu {
                Button("编辑…") { planner.editor = item }
                if !item.done {
                    Button("10 分钟后提醒") { planner.respond(item.id,minutes:10) }
                    Button("1 小时后提醒") { planner.respond(item.id,minutes:60) }
                }
                if let id = item.voice,let value = planner.book.voices.first(where: { $0.id.uuidString == id }) {
                    Button("查看语音记录") { model.manage(.journal); if value.audio { planner.voice.play(value.id) } }
                }
                Button("加入接力盘") { model.handoff.addText(item.title+"\n"+item.memo,source:"待办") }
                ScreenPin(model, "todo", item.id, inMenu: true)
                Button("删除…",role:.destructive) { remove = item }
            } label: { Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }.padding(12).launcherCard(radius: 12)
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(planner.highlighted == item.id ? Color.launcherAccent : Color.primary.opacity(0.08)))
    }
}
