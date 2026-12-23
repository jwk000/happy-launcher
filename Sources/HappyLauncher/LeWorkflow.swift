import Foundation

enum LeSource: String, CaseIterable {
    case tray = "接力盘选中项", clipboard = "当前剪贴板", image = "当前图片", result = "文本工具结果", input = "文本工具原文", voice = "最近转写", capture = "框选新截图"
    static func infer(_ text: String) -> Self {
        if text.leHas("截个图","截一张","截取","截图并","截图后","先截图","框选截图") { return .capture }
        if text.leHas("当前图片","这张截图","刚才的截图","最新截图","刚截的图") { return .image }
        if text.leHas("转写结果","最近转写","刚才的语音") { return .voice }
        if text.leHas("文本工具的结果","文本处理结果") { return .result }
        if text.leHas("文本工具原文","文本框里") { return .input }
        if text.leHas("剪贴板","剪切板","刚复制") && !text.leHas("接力盘","复制到剪贴板","写入剪贴板","复制到剪切板") { return .clipboard }
        return .tray
    }
}

enum LeWorkflow {
    // Locate each phrase once and apply transforms in spoken order, not dictionary order.
    static func compose(_ text: String, kinds: [HandoffKind]) throws -> HandoffFlow {
        var parts: [(Int,HandoffStep)] = []
        let s = text.lowercased()
        func put(_ tokens: [String], _ step: HandoffStep) {
            if let first = tokens.compactMap({ s.range(of:$0)?.lowerBound }).min() {
                parts.append((s.distance(from:s.startIndex,to:first),step))
            }
        }
        let destination: HandoffDestination
        if s.leHas("发给","发送","发到","发往","传到","发设备") { destination = .device }
        else if s.leHas("待办","待做","任务","todo") { destination = .todo }
        else if s.leHas("便签","笔记") { destination = .note }
        else if s.leHas("复制","拷贝","写入剪贴板") { destination = .copy }
        else if s.leHas("贴图","贴到桌面") { destination = .pin }
        else if s.leHas("文本工具","继续编辑") { destination = .text }
        else if s.leHas("批量","批处理") { destination = .batch }
        else if s.leHas("文件比较","目录比较","文件夹比较","比较两个目录","比较文件夹","对比目录") ||
            (s.leHas("比较","对比") && s.leHas("目录","文件夹") && !s.leHas("文本","csv","json")) { destination = .files }
        else if s.leHas("并排","滑动比较","打开图片比较") { destination = .compare }
        else { destination = .tray }
        let isDiff = s.leHas("比较","对比","找不同","差异","比对","diff")
        let imageDiff = isDiff && (s.leHas("图","像素") || (kinds.count == 2 && kinds.allSatisfy(\.isImage)))
        let textTarget = [.note,.todo,.text].contains(destination)
        if destination != .files && destination != .compare && isDiff {
            if imageDiff {
                put(["比较","对比","找不同","差异","比对","diff"],.init(op:textTarget || s.leHas("报告","摘要") ? .diffReport : .diff))
            } else if s.leHas("文件") && !s.leHas("文本","json","csv","表格","内容") && destination == .tray {
                return HandoffFlow(name:"文件比较",destination:.files)
            } else {
                let rule: TextOperation = s.contains("csv") ? .csvCompare : s.contains("json") ? .jsonCompare : s.leHas("表格","tsv") ? .tsvCompare : .compare
                put(["比较","对比","找不同","差异","比对","diff"],.init(op:.text,rule:rule))
            }
        }
        put(["ocr","识字","文字识别","识别文字","提取文字","识别图片","提取图片","识别截图","提取截图","提取图中","识别图中","读图"],.init(op:.ocr))
        put(["文件名","提取名称"],.init(op:.names))
        put(["路径"],.init(op:.paths))
        put(["整理来源","整理记录","整理成记录","汇总成","汇总为","带来源"],.init(op:.report))
        if !s.leHas("合并pdf","合并 pdf","合并目录") {
            put(["合并","拼成","拼在一起"],.init(op:.join))
        }
        let transforms: [([String],TextOperation)] = [
            (["去重","删除重复","移除重复","去掉重复"],.unique),(["去首尾","首尾空","两端空","修剪空"],.trim),
            (["空行","空白行"],.clean),(["排序","升序"],.sort),(["倒序","反转行"],.reverse),(["行号"],.number),
            (["大写"],.upper),(["小写"],.lower),(["sha256","sha-256"],.hash)
        ]
        for (keys,rule) in transforms { put(keys,.init(op:.text,rule:rule)) }
        if s.contains("json") {
            put(["格式化","美化"],.init(op:.text,rule:.format))
            put(["压缩","紧凑"],.init(op:.text,rule:.compact))
        }
        if s.contains("markdown") { put(["markdown"],.init(op:.text,rule:s.contains("csv") ? .csv : .tsv)) }
        if s.leHas("base64","url") {
            let decode = s.leHas("解码","还原")
            put(["base64","url"],.init(op:.text,rule:s.contains("url") ? (decode ? .decodeURL : .encodeURL) : (decode ? .decode64 : .encode64)))
        }
        if s.leHas("替换为","替换成","换成") {
            let tokens = text.leMatch(#"[「“"『]([^」”"』]+)[」”"』]\s*(?:替换为|替换成|换成)\s*[「“"『]([^」”"』]*)[」”"』]"#)
            guard tokens.count == 3 else { throw WorkspaceError.message("请用引号标出替换内容，例如「旧名」替换为「新名」。") }
            put(["替换为","替换成","换成"],.init(op:.text,rule:.replace,pattern:tokens[1],replacement:tokens[2]))
        }
        if s.leHas("缩小","缩图","最长边","缩放","压缩图片","缩到") {
            let digits = s.leMatch(#"(\d{2,6})\s*(?:像素|px|，|,|后|再|并|$)"#)
            let edge = digits.count == 2 ? Int(digits[1]) ?? 0 : 1280
            guard (1...32000).contains(edge) else { throw WorkspaceError.message("请指定 1 到 32000 之间的图片最长边。") }
            put(["缩小","缩图","最长边","缩放","压缩图片","缩到"],.init(op:.resize,edge:edge))
        }
        var steps = parts.sorted { $0.0 < $1.0 }.map(\.1)
        let wantsText = steps.first?.op == .text || steps.first?.op == .join || (steps.isEmpty && textTarget)
        if wantsText && !kinds.isEmpty && kinds.allSatisfy(\.isImage) { steps.insert(.init(op:.ocr),at:0) }
        else if wantsText && ((!kinds.isEmpty && kinds.allSatisfy(\.isFile)) || s.leHas("文本文件","txt","csv 文件","读取文件","读取文本")) {
            steps.insert(.init(op:.read),at:0)
        } else if steps.isEmpty && s.leHas("读取文件","读取文本") { steps.append(.init(op:.read)) }
        if steps.isEmpty && destination == .tray {
            if s.leHas("接力盘","放回","收集") && LeSource.infer(s) != .tray { steps = [.init(op:.keep)] }
            else { throw WorkspaceError.message("请说明要对材料做什么，例如「把接力盘里的文字合并、去重、排序，存为便签」。") }
        }
        let name = steps.isEmpty ? destination.rawValue : steps.prefix(3).map(\.title).joined(separator:" · ")
        return HandoffFlow(name:name,steps:steps,destination:destination)
    }
}
