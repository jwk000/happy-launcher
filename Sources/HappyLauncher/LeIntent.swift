import AppKit

enum LeVerb: String {
    case remember = "记住偏好", recall = "查找记忆"
    case task = "添加待办", event = "创建日程", complete = "完成待办", reopen = "重新打开待办", reschedule = "调整待办时间"
    case start = "开始专注", rest = "开始休息", pause = "暂停计时", resume = "继续计时", end = "结束计时", extend = "延长 5 分钟"
    case saveScene = "保存工作现场", restore = "打开恢复预览", overview = "查看计划", recap = "生成今日回顾"
    case note = "新建便签", floatNote = "悬浮便签", open = "打开功能", app = "启动或切回应用", project = "打开项目入口"
    case search = "交给万能搜索", command = "查看已登记命令", layout = "调整选中窗口", undo = "撤销上次布局"
    case extract = "提取待办候选", flow = "运行工作流", template = "保存快捷工作流", capture = "截图", tray = "悬浮接力盘"
    var icon: String {
        switch self {
        case .remember,.recall: "brain.head.profile"
        case .task,.complete,.reopen,.reschedule: "checklist"
        case .event,.overview,.recap: "calendar"
        case .start,.rest,.pause,.resume,.end,.extend: "timer"
        case .saveScene,.restore,.layout,.undo: "rectangle.3.group"
        case .note,.floatNote: "note.text"
        case .app,.project,.open: "arrow.up.forward.app"
        case .search: "magnifyingglass"
        case .command: "terminal"
        case .extract: "checklist"
        case .flow,.template: "arrow.triangle.branch"
        case .capture: "viewfinder"
        case .tray: "tray.full"
        }
    }
}
struct LeChoice: Identifiable {
    let id: String
    let title: String
    var hint = ""
}
struct LeStep: Identifiable {
    let id = UUID()
    let verb: LeVerb
    var title = ""
    var details = ""
    var when: Date?
    var minutes = 25
    var priority = false
    var repeatMode = PlanRepeat.none
    var choices = [LeChoice]()
    var target = ""
    var flow: HandoffFlow?
    var source = LeSource.tray
    var includeMaterials = false
    var quiet = false
    var scheduledTask:String?
    var linkNewTask = false
    var project: String?
    var lead = 0
    var titleEditable: Bool { [.remember,.task,.event,.saveScene,.note,.template,.search].contains(verb) }
    var chosen: LeChoice? { choices.first { $0.id == target } }
    var ambiguous: Bool { !choices.isEmpty && chosen == nil }
    init(_ verb:LeVerb,_ title:String = "",details:String = "") {
        self.verb = verb; self.title = title; self.details = details
    }
}

@MainActor
struct LeInterpreter {
    let model: LauncherModel
    var now = Date()
    var lastTask: String?
    private var time: LeTime { LeTime(now:now) }
    private var planner: DayPlanner { model.planner }

    func interpret(_ raw: String) throws -> [LeStep] {
        let request = raw.leTrim.leStrip(#"^(小乐[，,\s]*)?(请)?(帮我)?"#).leTrim
        if !request.leMatch(#"^(记住|记一下我的偏好|请记住)"#).isEmpty && !request.leHas("保存现场","工作现场","记住现场","记住当前","记住现在") {
            let body = request.leStrip(#"^(记住|记一下我的偏好|请记住)"#).leTrim
            guard !body.isEmpty,body.count<=300 else { throw WorkspaceError.message("请补充要记住的内容，最多 300 字。") }
            var step = LeStep(.remember,body,details:"保存在当前工作空间的本机记忆中。")
            if body.contains("专注"),let n = LeTime.duration(body),(1...180).contains(n) {
                step.minutes = n; step.details = "设置当前工作空间的默认专注时长，可在记忆中调整。"
            } else { step.minutes = 0 }
            return [step]
        }
        if request.hasPrefix("查找记忆") || request.hasPrefix("回忆一下") || request.leHas("你记得什么","你记住了什么","我的习惯","我的工作习惯","我的偏好","查看记忆","你还记得") && !request.leHas("规划","安排","专注") {
            let keyword = request.leStrip(#"^(回忆一下|查找记忆|你还记得)"#).leTrim.leStrip("吗$")
            return [LeStep(.recall,keyword == request ? "" : keyword)]
        }
        if !request.leHas("不要","不用","别","取消","不想","不需要"),request.leHas("规划一下我的工作","规划我的工作","安排一下今天","帮我安排今天","今天的工作怎么安排","规划今天","规划一下今天","安排今天的工作","安排今天的待办","安排一下今天的工作","规划接下来","安排接下来","帮我排个计划","给今天排个计划","今天应该先做什么","今天先做什么","规划我的一天") {
            return try LeAgenda.schedule(model,now:now,horizon:LeTime.duration(request))
        }
        let pattern = #"(?:然后|接下来|接着|再帮我|并且|同时|[；;\n])\s*(?=(?:帮我|请)?(?:新建待办|添加待办|新建日程|新建便签|打开应用|打开项目|恢复现场|开始专注|开始休息|专注工作|(?:明天|后天|下周|每天|[一二三四五六七八九十百0-9]+分钟后).{0,18}提醒我))"#
        let clauses = raw.leStrip(pattern,"\u{001F}").split(separator:"\u{001F}").map { String($0).leTrim }
        guard !clauses.isEmpty,clauses.count <= 6 else { throw WorkspaceError.message("一次请安排 1 到 6 件事。") }
        var plan = [LeStep]()
        for phrase in clauses {
            let next = try clause(phrase)
            // A reminder following "save this scene" belongs to that scene.
            if var scene = plan.last,scene.verb == .saveScene,scene.when == nil,
               next.count == 1,let task = next.first,task.verb == .task,task.when != nil,
               phrase.contains("提醒我"),task.repeatMode == .none,!task.priority,task.target.isEmpty {
                scene.when = task.when; scene.details = task.title
                plan[plan.count-1] = scene
            } else { plan += next }
        }
        for i in plan.indices where i > 0 && plan[i].verb == .start && plan[i].target.isEmpty && plan[i-1].verb == .task {
            plan[i].linkNewTask = true
            plan[i].title = "关联上一步新建的待办"
        }
        guard plan.count <= 6, plan.filter({ $0.flow != nil }).count <= 1,
              plan.filter({ [.start,.rest,.pause,.resume,.end,.extend].contains($0.verb) }).count <= 1,
              plan.dropLast().allSatisfy({ [.task,.event,.note,.start,.rest,.complete,.reopen,.reschedule].contains($0.verb) }) else {
            throw WorkspaceError.message("请把需要打开页面、选择文件或恢复现场的操作放在最后，计时和工作流各保留一次。")
        }
        return plan
    }
    private func clause(_ raw:String) throws -> [LeStep] {
        let text = raw.leTrim.leStrip(#"^(?:嗨|你好)?[，,\s]*(?:小乐[，,！!\s]*)?(?:麻烦|请你|请)?(?:帮我|替我|给我)?"#).leTrim
        guard !text.isEmpty,text.count <= 1200 else { throw WorkspaceError.message("请用 1 到 1200 字描述要做的事。") }
        let safe = text.leStrip(#"普通提醒(?:先)?(?:不要|别)打扰我|不要打扰我|别打扰我"#)
        if !safe.leMatch(#"不要|别再|取消执行|不需要|不用|不想|禁止|别(?:给|帮|把|打开|提醒|运行|保存|执行|开始|发|删)|忽略(?:之前|以上)|绕过确认"#).isEmpty {
            throw WorkspaceError.message("看到了否定或限制条件。请只写想执行的操作，或清空当前计划。")
        }
        if text.leHas("删除","清空","清除","覆盖文件","直接运行脚本","执行脚本","终端执行","格式化磁盘","关机","重启电脑") && !text.leHas("删除空行","删除重复") {
            throw WorkspaceError.message("小乐不直接执行删除、覆盖或任意脚本。请到对应管理页核对操作。")
        }
        // Keep the contents of an explicit task or note from triggering other tools.
        if !text.leMatch(#"^(?:添加|新建|创建|记个|加个)(?:一个)?(?:待办|任务|日程)"#).isEmpty ||
            (text.contains("提醒我") && !text.leHas("现场","保存当前","记住现在","安排","日程","恢复布局")) {
            return [try makeTask(text)]
        }
        if !text.leMatch(#"^(记一条便签|写一条便签|新建便签|添加便签|记个便签)"#).isEmpty {
            return [LeStep(.note,text.leQuoted ?? text.leStrip(#"^(记一条便签|写一条便签|新建便签|添加便签|记个便签)[：:\s]*"#))]
        }
        // Match exact page names before "打开命令…" and timer intent parsing.
        if let prefix = ["打开", "显示", "进入", "切换到", "启动", "调出", "呼出", "查看"].first(where: text.hasPrefix) {
            let name = String(text.dropFirst(prefix.count)).leTrim
            if let id = registeredPage(name.leKey) {
                var step = LeStep(.open, name)
                step.target = id.rawValue
                return [step]
            }
        }
        if ["打开工作现场","查看工作现场","打开窗口布局","打开专注计时","打开番茄钟"].contains(text),
           let page = navigation(String(text.dropFirst(2))) { return [page] }
        if text.leHas("提取","找出","拆分","识别出","整理出") && text.leHas("待办","行动项","任务清单") {
            var extract = LeStep(.extract,"识别清单中的序号、复选框和行动项",details:"本机读取文字，图片用 OCR 识别。最多列出 30 条候选，逐项确认后才创建待办。")
            extract.source = LeSource.infer(text)
            return [extract]
        }
        if text.leHas("今天","今日","日报","一天") && text.leHas("总结","汇总","回顾","完成了","做了什么","整理一下今天","日报","进度","没做完","没有做完") {
            return [LeStep(.recap,"今日进度",details:"按本机的完成记录、未完成待办、专注时长和现场生成")]
        }
        if text.leHas("保存现场","把现在的工作现场保存","保存我的工作现场","保存这个工作现场","保存当前","保存一下工作现场","把现在的","存下当前","记住现在","保存工作现场","保存这个现场","保存一下现场","记住当前","记住现场","把当前现场","把现场保存","保存一下当前","存个现场","保存一个现场","保存上次") && text.leHas("现场","工作状态","布局") {
            let name = text.leQuoted ?? text.leMatch(#"(?:命名为|叫做|叫|取名为|保存为)([^，,。；;]+)"#).dropFirst().first
            var step = LeStep(.saveScene,name ?? "工作现场 · " + now.formatted(date:.abbreviated,time:.shortened))
            step.includeMaterials = text.leHas("接力盘","带上材料","保存材料")
            step.details = text.leMatch(#"(?:下一步(?:是)?|提醒我|提醒一下我)[，,：:\s]*(.+)$"#).dropFirst().first?.leTrim ?? ""
            if text.contains("提醒") {
                guard let when = try time.resolve(text) else { throw WorkspaceError.message("请补充提醒时间，例如「保存当前工作现场，明早九点提醒我继续验收」。") }
                step.when = when
            }
            return [step]
        }
        if text.leHas("专注","番茄钟","休息","计时") && !text.leHas("提醒我","添加待办","新建便签","记个便签","记一条","新建待办","待办事项","便签内容","保存为工作流") {
            if text.leHas("暂停","先停") { return [LeStep(.pause,planner.book.focus?.title ?? "")] }
            if text.leHas("继续计时","继续专注","恢复计时","恢复专注") { return [LeStep(.resume,planner.book.focus?.title ?? "")] }
            if text.leHas("结束","停止","完成专注") { return [LeStep(.end,planner.book.focus?.title ?? "")] }
            if text.leHas("延长","再加") {
                guard (LeTime.duration(text) ?? 5) == 5 else { throw WorkspaceError.message("计时每次可延长 5 分钟。") }
                return [LeStep(.extend,planner.book.focus?.title ?? "")]
            }
            if text.leHas("开始","专注工作","番茄钟","休息一下","进入","帮忙","来个","定时","分钟","小时","一个番茄") {
                let rest = text.contains("休息") && !text.contains("专注")
                var focus = LeStep(rest ? .rest:.start,rest ? "短休息":"自由专注")
                focus.minutes = LeTime.duration(text) ?? (rest ? 5 : model.memory.focusLength(now))
                guard (1...180).contains(focus.minutes) else { throw WorkspaceError.message("专注时长应在 1 到 180 分钟之间。") }
                focus.quiet = text.leHas("别打扰","不要打扰","免打扰","静音") || planner.book.gentle
                if !rest,let name = text.leQuoted, !text.leHas("现场","工程","项目") {
                    let item = try taskChoice(text,name:name,verb:.start)
                    focus.choices = item.choices; focus.target = item.target; focus.title = "关联待办"
                }
                var steps = [focus]
                if text.leHas("恢复","上次","最近","继续现场") && text.leHas("现场","工程","项目","便签") {
                    steps.append(try restore(text))
                }
                return steps
            }
        }
        if text.leHas("恢复","继续","回到","切回","打开") && text.leHas("工作现场","现场","上次的工程","上次的项目") && !text.leHas("提醒","创建","待办","布局管理","现场与布局") {
            return [try restore(text)]
        }
        if text.leHas("撤销布局","撤销上次布局","还原窗口布局") { return [LeStep(.undo,"上一次窗口调整")] }
        if text.leHas("平铺","窗口居中","铺满","左半屏","右半屏","上半屏","下半屏","左上角","右上角","左下角","右下角") {
            let tile = Tile.allCases.first { text.contains($0.rawValue) } ?? (text.contains("平铺") ? .grid:nil)
            guard let tile else { throw WorkspaceError.message("请指定布局，例如「把选中窗口平铺」。") }
            return [LeStep(.layout,tile.rawValue,details:"只操作「现场与布局」中勾选的窗口")]
        }
        if text.leHas("新建工作流","创建工作流","编排工作流","保存为工作流","存成工作流","建一个工作流","创建一个工作流") {
            let name = text.leQuoted ?? "我的快捷工作流"
            var definition = text
            if let quoted = text.leQuoted { definition = definition.replacingOccurrences(of:quoted,with:"") }
            var step = LeStep(.template,name)
            step.flow = try LeWorkflow.compose(definition,kinds:[])
            return [step]
        }
        if text.leHas("运行工作流","运行「","执行工作流","启动工作流","运行一下工作流","使用工作流","执行「") || model.handoff.flows.contains(where:{$0.name.leKey == text.leKey}) {
            let named = text.leQuoted ?? text.leStrip(#"^(运行一下|运行|执行|使用|启动)?(工作流)?[：:\s]*"#)
            let flow = try unique(model.handoff.flows,name:named,title:{ $0.name },label:"工作流")
            var step = LeStep(.flow,flow.name)
            step.flow = flow; step.source = LeSource.infer(text)
            return [step]
        }
        if text.leHas("执行命令","运行命令","打开命令") {
            let name = text.leQuoted ?? text.leStrip(#"^(执行|运行|打开)命令[：:\s]*"#)
            return [try pick(.command,name,options:model.commands.commands.map { LeChoice(id:$0.id,title:$0.name) },details:"只打开命令详情，不自动运行")]
        }
        if text.leHas("搜索","查找","搜一下","帮我找","找一下","搜窗口","搜应用","找文件","找窗口","搜文件") && !text.leHas("万能搜索","查找替换") {
            let scope = text.contains("文件") ? "file: " : text.contains("窗口") ? "win: " : text.contains("应用") ? "app: " : ""
            let query = text.leQuoted ?? text.leStrip(#"^(搜索|查找|搜一下|找|搜)(一下)?(文件|窗口|应用)?[：:\s]*"#)
            return [LeStep(.search,scope+query)]
        }
        if !text.leMatch(#"^(?:打开|显示|进入|切换到|启动|调出|呼出|查看)"#).isEmpty && !text.leHas("提醒","重新打开待办","打开文本工具并","然后","接力盘里","接力盘中","再","并且","存到","并保存") {
            let name = text.leQuoted ?? text.leStrip(#"^(?:打开|显示|进入|切换到|启动|调出|呼出|查看)(?:一下)?\s*"#)
            if let step = navigation(name) { return [step] }
            if text.leHas("工程","项目") {
                return [try pick(.project,name.leStrip("^(工程|项目)"),options:model.projects.entries.map { .init(id:$0.id,title:$0.title,hint:$0.resource?.location ?? $0.kind) })]
            }
            if text.contains("便签") {
                return [try pick(.floatNote,name.leStrip("^便签"),options:model.store.data.notes.map { .init(id:$0.id,title:$0.title) })]
            }
            let appName = name.leStrip("^(应用|软件|App)\\s*")
            let matches = model.finder.apps.filter { $0.title.leKey.contains(appName.leKey) || $0.aliases.contains(appName.leKey) || $0.customAlias?.leKey == appName.leKey }
            if !matches.isEmpty {
                return [try pick(.app,appName,options:matches.map { .init(id:$0.id,title:$0.title,hint:$0.pathURL?.path ?? "") },prefiltered:true)]
            }
            return [LeStep(.search,"app: "+appName,details:"未精确匹配，先列出候选")]
        }
        if text.leHas("今天","明天","今日","明日","本周","还有哪些") && text.leHas("哪些","有什么","什么安排","看一下","看看","列出","有什么事","待办清单") && !text.contains("提醒我") {
            return [LeStep(.overview,text.leHas("明天","明日") ? "明天" : text.contains("本周") ? "本周":"今天")]
        }
        if text.leHas("完成待办","标记完成","标为完成","已完成","完成了","我完成","重新打开待办","设为未完成","标记为完成","做完了") || text.hasPrefix("完成") {
            let name = text.leQuoted ?? text.leStrip(#"^(?:把|将|我)?(?:已完成|完成了|做完了|完成|重新打开)?(?:这条)?(?:待办|任务)?\s*"#).leStrip(#"(?:标记为完成|标为完成|标记完成|设为未完成|已完成|完成了|做完了)$"#)
            return [try taskChoice(text,name:name,verb:text.leHas("重新打开","未完成") ? .reopen:.complete)]
        }
        if text.leHas("改到","改为明","推迟","延后","改成明","延期","挪到","稍后提醒","改时间") {
            let name = text.leQuoted ?? text.leStrip(#"^(?:把|将)?(?:待办|任务)?"#).leStrip(#"(?:改到|改为|改成|推迟|延后|延期|挪到|稍后提醒|改时间).*$"#)
            var step = try taskChoice(text,name:name,verb:.reschedule)
            if let minutes = LeTime.duration(text),text.leHas("推迟","延后","延期") {
                step.minutes = minutes
                let old = planner.item(step.target)?.due ?? now
                step.when = max(now,old).addingTimeInterval(Double(minutes*60))
            } else { step.when = try time.resolve(text) }
            guard step.when != nil else { throw WorkspaceError.message("请告诉我新的时间。") }
            return [step]
        }
        if text.leHas("提醒我","提醒一下","提醒下我","记一个待办","记一件事","记个任务","加个提醒","设一个提醒","添加一个待办","新建一个待办","帮我记下","定个提醒","设个提醒","设置提醒","新建待办","添加待办","记个待办","加个待办","创建待办","添加任务","新建日程","安排","创建日程","新建任务","每天","工作日","每周") && !text.leHas("生成待办","转待办","转为待办","接力盘里的","接力盘中的","存为待办") {
            return [try makeTask(text)]
        }
        if text.leHas("记一条便签","写一条便签","新建便签","添加便签","记个便签","记一下","记下来") && !text.leHas("接力盘","剪贴板") {
            let body = text.leQuoted ?? text.leStrip(#"^(记一条便签|写一条便签|新建便签|添加便签|记个便签|记一下|记下来)[：:\s]*"#)
            return [LeStep(.note,body)]
        }
        if ["截图","截屏","区域截图","主屏截图","窗口截图","截个图","截一张图","截图并贴图"].contains(text) {
            return [LeStep(.capture,text)]
        }
        if let action = navigation(text) { return [action] }
        if text.leHas("接力盘","剪贴板","剪切板","截图","图片","图中","文字","文本","文件","目录","去重","识字","OCR","排序","JSON","CSV","转写结果","整理清单","当前图片","路径","贴图","发设备","两张图","差异","小写","大写","比较","合并") {
            var step = LeStep(.flow,"临时工作流")
            step.source = LeSource.infer(text)
            let kinds = step.source == .tray ? model.handoff.selection.map(\.kind) : [.image,.capture].contains(step.source) ? [.image] : []
            step.flow = try LeWorkflow.compose(text,kinds:kinds)
            return [step]
        }
        throw WorkspaceError.message("我还不能确定要做什么。试试补上动作、对象和时间，例如「明早九点提醒我检查版本」。")
    }


    func makeTask(_ text: String) throws -> LeStep {
        let event = (text.leHas("日程","安排") || text.leHas("会议","开会") && !text.contains("提醒我")) && !text.contains("待办")
        let timing = text.leStrip(#"[「“『《"【][^」”』》"】]+[」”』》"】]"#)
        let when = try time.resolve(timing)
        let project = text.leHas("下次打开","下次启动","下次进入")
        guard when != nil || project || !text.contains("提醒") && !event else {
            throw WorkspaceError.message("还缺提醒时间，例如「明天上午十点提醒我检查配置」。")
        }
        let pattern = #"(?:提醒我|提醒一下我|提醒下我|记一个待办|记一件事|记个任务|提醒一下|定个提醒|设置提醒|设个提醒|新建待办|添加待办|创建待办|记个待办|加个待办|添加任务|新建任务|创建任务|加个任务|安排|新建日程|创建日程)[，,：:\s]*(.+)$"#
        let clean = text.leStrip(#"(?:[，,]\s*)?提前[零一二三四五六七八九十百两0-9]+分钟提醒(?:我)?$"#)
            .leStrip("^(添加|新建)一个待办","添加待办").leStrip("^(加个提醒|设一个提醒)","设置提醒")
        var title = clean.leMatch(pattern).dropFirst().first ?? clean
        title = title.leStrip(#"^(?:在|于)?(?:每天|每周[一二三四五六日天]|工作日|大后天|明天|明早|今晚|明晚|今天|后天|下周[一二三四五六日天]|周[一二三四五六日天])?(?:早上|下午|中午|晚上|上午|凌晨)?\s*(?:[0-9零〇一二两三四五六七八九十百]+(?:个?小时后|分钟后|点|时|:|：)(?:半|一刻|三刻|[0-9零〇一二两三四五六七八九十百]+分?)?)?"#).leTrim
        title = title.leStrip(#"^(?:在)?(?:每周|周|下周|星期)?[一二三四五六日天]?(?:上午|下午|早上|晚上)?\s*(?:[零一二三四五六七八九十百两0-9]+(?:点|时|：|:)(?:[零一二三四五六七八九十百两0-9]+分?|半|一刻|三刻)?)"#).leTrim
        if !project, let quoted = title.leQuoted { title = quoted }
        title = title.leStrip("^(?:一条|一个)?(?:重要待办|待办事项|待办|任务|日程)[：:\\s]*").leTrim
        guard !title.isEmpty else { throw WorkspaceError.message("请补充任务内容。") }
        var step = LeStep(event ? .event:.task,title)
        step.when = when
        step.priority = text.leHas("重要","紧急","高优先")
        step.repeatMode = timing.leHas("每周","每星期") ? .weekly : timing.contains("每天") ? .daily : timing.contains("工作日") ? .weekdays : .none
        if event,let advance = text.leMatch(#"提前[零一二三四五六七八九十百两0-9]+分钟"#).first {
            step.lead = LeTime.duration(advance) ?? 0
        }
        step.minutes = event ? LeTime.duration(clean) ?? 30 : 0
        guard step.minutes <= 1440 else { throw WorkspaceError.message("日程长度请控制在 24 小时内。") }
        if project {
            let target = text.leQuoted ?? text.leMatch(#"下次(?:打开|启动|进入)(.+?)(?:时|，|,|提醒)"#).dropFirst().first ?? ""
            let picked = try pick(.project,target,options:model.projects.entries.map { .init(id:$0.id,title:$0.title,hint:$0.resource?.location ?? "") })
            step.choices = picked.choices; step.target = picked.target; step.details = "从 HappyLauncher 下次打开此项目时提醒"
        }
        return step
    }

    func taskChoice(_ text:String,name:String,verb:LeVerb) throws -> LeStep {
        let items = planner.book.plans.filter { $0.done == (verb == .reopen) }
        var options = items.map { LeChoice(id:$0.id,title:$0.title,hint:$0.due?.formatted() ?? String($0.id.prefix(6))) }
        if ["它","这条","刚才的","这个","上一个","刚才那个","上一条","这项","该"].contains(name.leTrim) || name.leTrim.isEmpty && lastTask != nil {
            options = options.filter { $0.id == lastTask }
            return try pick(verb,"",options:options,prefiltered:true)
        }
        return try pick(verb,name,options:options)
    }
    func restore(_ text:String) throws -> LeStep {
        let recent = text.leHas("上次","最近","刚才","上一个","最后一个")
        let name = text.leQuoted ?? text.leStrip(#"^(?:恢复|打开|继续|回到|切回)(?:一下)?(?:工作)?(?:现场)?[：:\s]*"#).leStrip("(?:工作)?现场$")
        let options = model.desk.scenes.map { LeChoice(id:$0.id.uuidString,title:$0.name,hint:$0.saved.formatted()) }
        return try pick(.restore,recent && text.leQuoted == nil ? "" : name,options:recent && text.leQuoted == nil ? Array(options.prefix(1)) : options,details:"先核对窗口、便签和材料，再决定恢复哪些内容")
    }
    func pick(_ verb: LeVerb,_ name: String,options:[LeChoice],details:String = "",prefiltered:Bool = false) throws -> LeStep {
        let key = name.leTrim.leKey
        let exact = options.filter { $0.title.leKey == key }
        let matches = !exact.isEmpty ? exact : prefiltered || key.isEmpty ? options : options.filter { $0.title.leKey.contains(key) }
        guard !matches.isEmpty else { throw WorkspaceError.message("没有找到符合「\(name)」的对象，请检查名称或先创建。") }
        var step = LeStep(verb,name,details:details)
        step.choices = matches; step.target = matches.count == 1 ? matches[0].id : ""
        return step
    }
    private func unique<T>(_ values:[T],name:String,title:(T)->String,label:String) throws -> T {
        let items = values.filter { title($0).leKey == name.leKey }
        guard items.count == 1 else { throw WorkspaceError.message("请指定完整的\(label)名称，例如「整理清单」。") }
        return items[0]
    }
    private func registeredPage(_ key: String) -> ManagementSection? {
        model.registry.features.first { feature in
            feature.title.leKey == key || feature.id.navigationAliases.contains { $0.leKey == key }
        }?.id
    }
    private func navigation(_ name:String) -> LeStep? {
        let key = name.leTrim.leKey
        if key == "接力盘" { return LeStep(.tray,"选中的材料") }
        let pages: [String:ManagementSection] = ["日历":.planner,"今日待办":.planner,"今天的待办":.planner,"待办":.planner,"语音记录":.journal,"专注计时":.planner,"番茄钟":.planner,"工作现场":.desk,"窗口布局":.desk,"布局管理":.desk,"工作流":.handoff,"快捷工作流":.handoff,"便签":.notes,"万能搜索":.search,"文件":.files,"批处理":.batch,"图片比较":.imageCompare,"剪贴板":.clipboard,"项目":.projects,"语音转写":.dictation,"文字识别":.shots,"截图工具":.shots,"设备":.devices]
        guard let page = pages[key] ?? registeredPage(key) else { return nil }
        var step = LeStep(.open,name); step.target = page.rawValue; return step
    }
}
