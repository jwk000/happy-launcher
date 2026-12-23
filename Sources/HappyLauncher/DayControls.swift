import SwiftUI

struct FocusControls: View {
    @ObservedObject var planner: DayPlanner
    var compact = false
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            if let block = planner.book.focus {
                TimelineView(.periodic(from:.now,by:1)) { context in
                    HStack(spacing:14) {
                        ZStack {
                            Circle().stroke(Color.primary.opacity(0.18),lineWidth:5)
                            Circle().trim(from:0,to:block.fraction(context.date))
                                .stroke(Color.launcherAccent,style:StrokeStyle(lineWidth:5,lineCap:.round)).rotationEffect(.degrees(-90))
                            Image(systemName:block.rest ? "cup.and.saucer.fill" : "timer").font(.title2)
                        }.frame(width:compact ? 42:60,height:compact ? 42:60)
                        VStack(alignment:.leading,spacing:3) {
                            Text(block.title).font(.headline).lineLimit(1)
                            Text(block.clock(context.date)).font(.system(size:compact ? 26:35,weight:.semibold,design:.rounded)).monospacedDigit()
                        }
                        Spacer(minLength:0)
                    }
                }
                HStack {
                    Button(block.end == nil ? "继续" : "暂停") { planner.pause() }
                    Button("+5 分钟") { planner.extend() }
                    Button("结束") { planner.finish(); planner.tick() }
                    if !compact { Button("取消") { planner.finish(cancel:true); planner.tick() } }
                }.controlSize(.small)
            } else if let finished = planner.book.finished {
                Label(finished.rest ? "休息结束" : "专注完成",systemImage:"checkmark.circle.fill").font(.headline)
                Text(finished.title).lineLimit(1)
                HStack {
                    if !finished.rest { Button("休息 5 分钟") { planner.beginFocus(minutes:5,rest:true) } }
                    Button("下一轮") { planner.beginFocus(minutes:planner.focusMinutes,itemID:planner.focusItem) }
                    Button("收起") { planner.dismissFinish() }
                }.controlSize(.small)
            } else {
                if !compact {
                    HStack {
                        Label("专注计时",systemImage:"timer").font(.headline)
                        Spacer()
                        Button { planner.model.desktop.show(.planner) } label: { Image(systemName:"pip.enter") }.help("悬浮计时")
                    }
                    Picker("关联待办",selection:$planner.focusItem) {
                        Text("自由专注").tag(String?.none)
                        ForEach(planner.book.plans.filter { !$0.done }) { Text($0.title).tag(Optional($0.id)) }
                    }.labelsHidden().frame(maxWidth:.infinity).lineLimit(1)
                    HStack {
                        Stepper("\(planner.focusMinutes) 分钟",value:$planner.focusMinutes,in:1...180)
                        Spacer()
                        Menu("预设") { ForEach([5,15,25,45,60,90],id:\.self) { n in Button("\(n) 分钟") { planner.focusMinutes = n } } }.fixedSize()
                    }
                }
                HStack {
                    Button("专注 \(planner.focusMinutes) 分钟",systemImage:"play.fill") {
                        planner.beginFocus(minutes:planner.focusMinutes,itemID:planner.focusItem)
                    }.buttonStyle(LauncherActionStyle()).fixedSize()
                    Button("休息 5 分钟") { planner.beginFocus(minutes:5,rest:true) }
                }.controlSize(.small)
            }
        }
        .padding(compact ? 10:16).frame(maxWidth:.infinity,alignment:.leading).launcherPanel(radius: 15)
    }
}

struct DayNudge: View {
    @ObservedObject var planner: DayPlanner
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                CompanionFace(headphones:false).frame(width:27,height:27)
                Text("小乐提醒").font(.headline)
                Spacer()
                Button("日程") { planner.model.manage(.planner); planner.model.desktop.close(.nudge) }
                Button { planner.model.desktop.close(.nudge) } label: { Image(systemName:"xmark.circle") }
            }.buttonStyle(.plain).foregroundStyle(Color.launcherAccent)
            if let ended = planner.book.finished, ended.id.uuidString == planner.promptID {
                Text((ended.rest ? "休息结束" : "本轮结束") + " · " + ended.title).lineLimit(1)
                HStack {
                    if let item = planner.item(ended.itemID),!item.done {
                        Button("完成待办") { planner.toggle(item.id); planner.dismissFinish() }
                    }
                    if !ended.rest { Button("休息 5 分钟") { planner.beginFocus(minutes:5,rest:true) } }
                    Button("知道了") { planner.dismissFinish() }
                }
            } else if let value = planner.item(planner.promptID) {
                Text(value.title).lineLimit(2)
                HStack {
                    Button(value.scene == nil ? "查看" : "继续现场") { planner.resume(value) }.buttonStyle(LauncherActionStyle())
                    Button("10 分钟后") { planner.respond(value.id,minutes:10) }
                    Button("完成") { planner.toggle(value.id) }
                    Button("忽略") { planner.respond(value.id) }
                }
            }
        }.padding(15).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .controlSize(.small)
            .launcherPanel()
    }
}

struct DayMini: View {
    @ObservedObject var planner: DayPlanner
    var body: some View {
        VStack(spacing:9) {
            FocusControls(planner:planner,compact:true)
            HStack {
                Text("今天 · \(planner.today(Date()).filter{!$0.done}.count) 项待办").font(.headline)
                Spacer()
                Button("新建") { planner.model.manage(.planner); planner.create() }
                Button("日历") { planner.page = .calendar; planner.model.manage(.planner) }
            }.controlSize(.small)
            ScrollView {
                VStack {
                    ForEach(planner.today(Date()).filter { !$0.done }) { item in
                        HStack {
                            Button { planner.toggle(item.id) } label: { Image(systemName:"circle") }
                            Button(item.title) { planner.show(item) }.lineLimit(1)
                            Spacer()
                            if let time = item.due { Text(time,style:.time).font(.caption) }
                            Button { planner.respond(item.id,minutes:10) } label: { Image(systemName:"clock.badge") }.help("10 分钟后提醒")
                        }.buttonStyle(.plain)
                    }
                }
            }
            VoiceControls(journal:planner.voice)
        }
    }
}

struct DayCard: View {
    @ObservedObject var planner: DayPlanner
    let card: CardPlacement
    var body: some View {
        let all = card.kind == "todo" ? [planner.item(card.sourceID)].compactMap{$0} :
            card.kind == "agenda" ? planner.forDay(Date()) : planner.today(Date()).filter { !$0.done }
        VStack(alignment:.leading,spacing:6) {
            if card.kind == "focus" && card.size.showsDetails {
                FocusControls(planner:planner)
            } else if card.kind == "focus" {
                if let block = planner.book.focus {
                    TimelineView(.periodic(from:.now,by:1)) { ctx in
                        Text(block.clock(ctx.date) + " · " + block.title).monospacedDigit().lineLimit(1)
                    }
                    Button(block.end == nil ? "继续" : "暂停") { planner.pause() }
                } else { FocusControls(planner:planner,compact:true) }
            } else {
                ForEach(Array(all.prefix(card.size.showsDetails ? 5 : 1))) { item in
                    HStack {
                        Button { planner.toggle(item.id) } label: { Image(systemName:item.done ? "checkmark.circle.fill" : "circle") }
                        Button(item.title) { planner.show(item) }.lineLimit(1)
                        Spacer()
                        if let due = item.due { Text(due,style:.time).font(.caption) }
                    }.buttonStyle(.plain)
                }
                if all.isEmpty { Text("暂无安排").foregroundStyle(.secondary) }
                if card.kind == "agenda" { Button("打开月历") { planner.page = .calendar; planner.model.manage(.planner) } }
                else if card.kind == "todo",let task = all.first,task.scene != nil { Button("继续现场") { planner.resume(task) } }
                else { Button("添加待办") { planner.model.manage(.planner); planner.create() } }
            }
        }.controlSize(.small)
    }
}

struct VoiceControls: View {
    var showLink = true
    @ObservedObject var journal: VoiceJournal
    var body: some View {
        HStack {
            if journal.recording {
                Text(String(format:"● %02d:%02d",journal.seconds/60,journal.seconds%60)).foregroundStyle(.red).monospacedDigit()
                Button("停止保存") { journal.stop(save:true) }
                Button("丢弃") { journal.stop(save:false) }
            } else if journal.pending != nil {
                Button("重试保存") { journal.retry() }
            } else {
                Button("本地录音",systemImage:"mic.fill") { journal.start() }.disabled(journal.requesting)
                if showLink { Button("记录") { journal.planner.model.manage(.journal) } }
            }
        }.controlSize(.small)
    }
}
