import SwiftUI

struct LeWorkspace: View {
    @ObservedObject var center:XiaoLe
    @ObservedObject var keys:GlobalHotKey
    @State private var configuring = false
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:4) {
                    LauncherHeading(title: "小乐助手", icon: "sparkles")
                    Text("用一句话安排工作，核对计划后再执行。").foregroundStyle(.secondary)
                }
                Spacer()
                LeMindButton(center:center)
                Button(keys.assistantError.isEmpty ? keys.assistantChoice.title : "快捷键冲突",systemImage:"keyboard") { configuring.toggle() }
                    .popover(isPresented:$configuring) { DictationShortcutControl(hotKey:keys,assistant:true).padding().frame(width:480).launcherPresentation() }
                Button("悬浮",systemImage:"pip.enter") { center.model.desktop.show(.assistant) }
                ScreenPin(center.model, "assistant", "tool")
            }
            AssistantContent(center: center, compact: false)
        }.padding(24)
    }
}

struct LePanel:View {
    @ObservedObject var center:XiaoLe
    var body: some View {
        VStack(spacing:12) {
            HStack {
                CompanionFace(headphones:false).frame(width:28,height:28)
                Text("问小乐").font(.headline)
                Spacer()
                Image(systemName:"line.3.horizontal").foregroundStyle(.secondary)
                Spacer()
            }.overlay(MusicDragArea())
            .overlay(alignment:.trailing) {
                HStack(spacing:14) {
                    LeMindButton(center:center,compact:true)
                    Button {
                        center.model.manage(.assistant); center.model.desktop.close(.assistant)
                    } label: { Image(systemName:"arrow.up.left.and.arrow.down.right") }.help("在管理中心打开")
                    Button { center.model.desktop.close(.assistant) } label: { Image(systemName:"xmark.circle.fill") }.help("收起小乐")
                }.buttonStyle(.plain)
            }
            AssistantContent(center: center, compact: true)
        }.padding(16)
            .launcherPanel()
            .onExitCommand { center.model.desktop.close(.assistant) }
    }
}

enum AssistantArea: String, CaseIterable {
    case ask = "问小乐", tasks = "任务", automation = "自动化", projects = "项目空间", tools = "工具与连接"

    var aliases: [String] {
        switch self {
        case .ask: ["问小乐"]
        case .tasks: ["小乐任务", "持续任务", "智能执行"]
        case .automation: ["自动化", "小乐技能", "技能中心", "自动化模板", "学到的操作"]
        case .projects: ["项目空间", "项目知识库", "AI 工作空间"]
        case .tools: ["工具与连接", "应用连接器", "连接器", "插件库", "授权管理"]
        }
    }

    static func matching(_ name: String) -> Self? {
        allCases.first { $0.aliases.contains(where: { $0.leKey == name.leKey }) }
    }
}

private struct AssistantContent: View {
    @ObservedObject var center: XiaoLe
    let compact: Bool
    private var model: LauncherModel { center.model }
    var body: some View {
        Picker("小乐助手", selection: Binding(get: { center.area }, set: { area in
            if area == .tasks {
                let hub = model.goals
                if hub.current == nil && hub.draft == nil && !hub.editing { hub.begin(center.prompt) }
            }
            center.area = area
        })) {
            ForEach(AssistantArea.allCases, id: \.self) { area in Text(area.rawValue).tag(area) }
        }.pickerStyle(.segmented).labelsHidden().disabled(center.active)
        switch center.area {
        case .ask:
            HStack(alignment: .top, spacing: 18) {
                LeConsole(center: center, compact: compact)
                if !compact {
                    LeSidebar(center: center, planner: model.planner, handoff: model.handoff).frame(width: 239)
                }
            }
        case .tasks: GoalBoard(hub: model.goals, store: model.store, compact: compact)
        case .automation:
            AutomationDesk(library: model.skills, memory: model.memory, tray: model.handoff, hub: model.goals, compact: compact, category: $center.automationCategory)
        case .projects: ProjectSpace(base: model.knowledge)
        case .tools: ToolConnections(hub: model.goals, plugins: model.engine.library, compact: compact, category: $center.toolsCategory)
        }
    }
}

struct LeCard:View {
    @ObservedObject var center:XiaoLe
    let size:CardSize
    @State private var query = ""
    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            if size.showsDetails {
                HStack { CompanionFace(headphones:false).frame(width:32,height:32); Text("今天想做什么？").font(.headline) }
                LeHints(center,compact:true,card:true)
                GoalCardLink(hub:center.model.goals)
                ForEach(LeConsole.examples.prefix(1),id:\.0) { pair in Button(pair.0) { show(pair.1) }.buttonStyle(.plain) }
            }
            if !size.showsDetails {GoalCardLink(hub:center.model.goals)}
            VoiceTextField("告诉小乐要做什么…",text:$query).textFieldStyle(.roundedBorder).onSubmit { show(query) }
            Button("问小乐",systemImage:"sparkles") { show(query) }.controlSize(.small)
        }
    }
    private func show(_ text:String) {
        center.model.desktop.showQuestion()
        if !text.leTrim.isEmpty { center.suggest(text); query = "" }
    }
}

private struct LeSidebar:View {
    @ObservedObject var center:XiaoLe
    @ObservedObject var planner:DayPlanner
    @ObservedObject var handoff:HandoffCenter
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:13) {
                GoalCardLink(hub: center.model.goals)
                Label("当前上下文",systemImage:"square.stack.3d.up").font(.headline)
                Button { center.model.desktop.show(.handoff) } label: {
                    HStack { Text("接力盘"); Spacer(); Text("已选 \(handoff.selection.count) 项"); Image(systemName:"chevron.right") }
                }.buttonStyle(.plain)
                if let scene = center.model.desk.scenes.first {
                    Button { center.suggest("继续上次的工作现场") } label: {
                        Label(scene.name,systemImage:"rectangle.3.group").lineLimit(1)
                    }.buttonStyle(.plain)
                }
                Button { center.suggest("今天有哪些待办") } label: {
                    Label("今天还有 \(planner.today(Date()).filter{!$0.done}.count) 项",systemImage:"checklist")
                }.buttonStyle(.plain)
                Divider()
                Text("快捷工作流").font(.headline)
                ForEach(handoff.flows.prefix(7)) { flow in
                    Button { center.suggest("运行工作流「\(flow.name)」") } label: {
                        HStack {
                            Image(systemName:"arrow.triangle.branch").foregroundStyle(Color.launcherAccent)
                            Text(flow.name).lineLimit(1)
                            Spacer()
                            Image(systemName:"arrow.up.left").font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(flow.summary)
                }
                Divider()
                HStack {
                    Text("本次会话").font(.headline); Spacer()
                    Button("清空") { center.clear() }.buttonStyle(.link).disabled(center.active)
                }
                if center.history.isEmpty {
                    Text("运行后可从这里重新生成计划。退出应用后清空历史。").foregroundStyle(.secondary).font(.callout)
                }
                ForEach(center.history) { receipt in
                    Button { center.suggest(receipt.request) } label: {
                        VStack(alignment:.leading,spacing:4) {
                            Text(receipt.request).lineLimit(2)
                            Text(receipt.message).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.buttonStyle(.plain)
                }
            }.padding(15)
        }.launcherCard(radius: 16)
    }
}

private struct LeConsole:View {
    @ObservedObject var center:XiaoLe
    let compact:Bool
    @FocusState private var focused:Bool
    @State private var online = false
    @State private var cloud = false
    @State private var settings = false
    static let examples = [
        ("检索项目知识","项目知识 上次怎么处理发布问题"),
        ("智能排程","规划接下来两小时的工作"),
        ("记住偏好","记住我习惯每次专注四十五分钟"),
        ("查看工作记忆","你记住了什么"),
        ("保存现场，明早继续","保存当前工作现场「版本验收」，明天上午十点提醒我继续检查气球活动的 UI"),
        ("今天进展如何","帮我整理一下今天完成了哪些事情，还有哪些工作没有做完"),
        ("专注 45 分钟","我想专注四十五分钟，普通提醒先不要打扰我"),
        ("双图差异转待办","把接力盘里的两张图片比较一下，生成差异报告，保存成一条待办"),
        ("创建资源整理工作流","创建工作流「整理资源名」，读取文本文件，合并，去首尾空格，删除空行，去重，自然排序，打开文本工具"),
        ("从材料提取待办","从接力盘里提取待办事项"),
        ("下一次提醒","三十分钟后提醒我检查构建结果")
    ]
    private var voice:Dictation { center.voice }
    private var model:LauncherModel { center.model }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            composer
            if !model.memory.error.isEmpty {Text(model.memory.error).font(.caption).foregroundStyle(.orange)}
            if !center.feedback.isEmpty {
                Label(center.feedback,systemImage:"info.circle").font(.callout).foregroundStyle(.orange)
                    .lineLimit(3).textSelection(.enabled)
            }
            ScrollView {
                VStack(alignment:.leading,spacing:11) {
                    if center.hasPlan {
                        HStack {
                            Text("操作计划").font(.headline)
                            Text("·  \(center.steps.count) 步").foregroundStyle(.secondary)
                            Spacer()
                            Button("清除计划") { center.invalidate() }.buttonStyle(.link).disabled(center.busy)
                        }
                        if !center.rationale.isEmpty {Text(center.rationale).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)}
                        ForEach($center.steps) { $step in
                            LeStepView(step:$step,center:center)
                        }
                    }
                    if let query=center.knowledgeQuery {
                        KnowledgeAnswer(base:model.knowledge,query:query)
                    } else if let query=center.skillQuery {
                        SkillMatches(library:model.skills,query:query)
                    } else if !center.prompt.isEmpty && !center.active && !center.hasPlan && center.result.isEmpty &&
                                center.prompt.count>=2 && model.memory.profile.proactive && model.planner.book.focus==nil &&
                                !model.skills.match(center.prompt).isEmpty {
                        SkillMatches(library:model.skills,query:center.prompt)
                    }
                    if !center.hasPlan && center.candidates.isEmpty && (center.prompt.isEmpty || !center.result.isEmpty) {
                        LeHints(center,compact:compact)
                    }
                    if !center.result.isEmpty { receipt }
                    if !center.hasPlan && center.result.isEmpty && center.skillQuery==nil && center.knowledgeQuery==nil { starters }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(2)
            }
            if !center.candidates.isEmpty {
                HStack {
                    Button("取消") { center.invalidate() }
                    Spacer()
                    Button("创建选中待办 · \(center.candidates.filter(\.selected).count)") { center.commitCandidates() }.buttonStyle(LauncherActionStyle())
                }
            } else if center.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(center.progress).lineLimit(1); Spacer()
                    Button("停止") { center.cancel() }
                }
            } else if center.hasPlan {
                HStack {
                    if center.steps.allSatisfy({$0.verb == .task && $0.target.isEmpty && $0.repeatMode == .none}) {
                        Button("转持续任务"){model.goals.importPlan(center)}.disabled(!center.canRun)
                    } else if let flow = center.steps.first?.flow {
                        Button("编辑步骤 / 另存") { center.editFlow(flow) }
                    } else { Text("确认前不会执行").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("确认执行",systemImage:"play.fill") {
                        Task { await center.execute() }
                    }.buttonStyle(LauncherActionStyle()).controlSize(.large)
                        .disabled(!center.canRun || center.steps.contains { center.validation($0) != nil })
                }
            }
        }.onAppear { focused = true }
            .onChange(of:center.focus) { _,_ in focused = true }
            .task { await center.speechAvailability() }
            .onDisappear { if center.voice.active { center.voice.cancel() } }
            .sheet(isPresented:$settings) { LeMindView(memory:model.memory,page:2) }
            .sheet(isPresented:$cloud) { LeSendView(center:center) }
            .confirmationDialog("使用 Codex 联网转写这次语音指令？",isPresented:$online,titleVisibility:.visible) {
                Button("开始录音，停止后上传转写") { center.speak(local:false) }
            } message: {
                Text("仅发送这次录音，最长 60 秒。转写后先显示计划。也可取消后直接输入文字。")
            }
    }
    private var composer: some View {
        VStack(alignment:.leading,spacing:12) {
            VoiceTextField("例如，明早 9 点提醒我核对交付清单", text: Binding(
                get: { voice.active ? voice.draft : center.prompt },
                set: { if !voice.active { center.prompt = $0 } }
            ), axis: .vertical)
                .font(.system(size:compact ? 16:18,weight:.medium)).lineLimit(2...4).textFieldStyle(.plain)
                .focused($focused).disabled(center.busy || voice.active)
            if voice.active {
                HStack {
                    Image(systemName:"waveform").foregroundStyle(Color.launcherAccent)
                    Text(voice.phase == .recording ? "正在听 · \(voice.seconds) s" : voice.phase == .authorizing ? "等待麦克风授权" : "转写中…")
                    Spacer()
                    Text(voice.localOnly ? "本机普通话" : "Codex 联网").font(.caption)
                }
                HStack {
                    Button("取消") { voice.cancel() }
                    if voice.phase == .recording { Button("停止并理解") { voice.toggle() }.buttonStyle(LauncherActionStyle()) }
                }
            } else {
                if case .failed(let reason) = voice.phase { Text(reason).font(.caption).foregroundStyle(.orange) }
                if voice.phase == .denied { Text("请在系统设置中允许麦克风访问。").font(.caption) }
                HStack(spacing:10) {
                    if center.localSpeech {
                        Button("语音规划",systemImage:"waveform") { center.speak(local:true) }.help("本机识别，停止后生成计划")
                    }
                    Menu {
                        Button("使用 Codex 联网转写…") { online = true }
                        if !model.dictation.text.isEmpty { Button("使用最近的听写结果") { center.suggest(model.dictation.text) } }
                        Button("打开语音记录") { model.manage(.journal) }
                    } label: { Label(center.localSpeech ? "更多" : "语音指令",systemImage:center.localSpeech ? "ellipsis.circle":"mic.fill") }.fixedSize()
                    Spacer()
                    if !center.prompt.isEmpty {
                        Button { center.prompt = ""; voice.cancel(); focused = true } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain)
                    }
                    Button("大模型") {
                        if model.memory.archive.modelID.isEmpty || center.prompt.leTrim.isEmpty {settings = true}
                        else {cloud = true}
                    }.help("设置 OpenAI 或预览本次发送内容")
                    Button(center.hasPlan ? "重新解析" : "生成计划",systemImage:"sparkles") { center.plan() }
                        .buttonStyle(LauncherActionStyle()).keyboardShortcut(.return,modifiers:.command)
                        .disabled(center.prompt.leTrim.isEmpty)
                }.disabled(center.busy)
            }
        }.padding(16).frame(maxWidth:.infinity,alignment:.leading).launcherPanel(radius: 15)
    }
    private var starters: some View {
        VStack(alignment:.leading,spacing:11) {
            Text("试着这样说").font(.headline)
            ForEach(Self.examples,id:\.0) { example in
                Button { center.suggest(example.1) } label: {
                    HStack(spacing:12) {
                        Image(systemName:"text.bubble").foregroundStyle(Color.launcherAccent)
                        VStack(alignment:.leading,spacing:4) {
                            Text(example.0).fontWeight(.medium)
                            if !compact { Text(example.1).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        Spacer()
                        Image(systemName:"arrow.up.left").foregroundStyle(.secondary)
                    }.padding(compact ? 9:12).background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:11))
                }.buttonStyle(.plain).disabled(center.active)
            }
            Text("⌘ ↩ 生成计划 · 本机按已支持的动作解析，语音不会自动执行。").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var receipt: some View {
        VStack(alignment:.leading,spacing:12) {
            Label("执行结果",systemImage:"checkmark.circle.fill").font(.headline).foregroundStyle(Color.launcherAccent)
            ForEach($center.candidates) { $candidate in
                VStack(alignment:.leading,spacing:4) {
                    HStack {
                        Toggle("",isOn:$candidate.selected).labelsHidden()
                        VoiceTextField("待办标题",text:$candidate.title).textFieldStyle(.roundedBorder)
                    }
                    Text(candidate.origin+" · "+candidate.original).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
            }
            Text(center.result).lineSpacing(5).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
            HStack {
                Button("复制") { model.copy(center.result) }
                Button("接力") { model.handoff.addText(center.result,source:"小乐助手") }
                Button("存为便签") { model.manage(.notes,objectID:model.store.createNote(title:"小乐 · " + String(center.prompt.prefix(20)),text:center.result)) }.disabled(model.store.isReadOnly)
                Spacer()
                Button("下一条") { center.prompt = ""; focused = true }
            }.controlSize(.small)
        }.padding(15).launcherCard(radius: 13)
    }
}
