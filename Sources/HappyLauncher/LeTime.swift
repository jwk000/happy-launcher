import Foundation

extension String {
    func leHas(_ words: String...) -> Bool {
        words.contains { localizedCaseInsensitiveContains($0) }
    }
    func leMatch(_ pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern:pattern,options:[.caseInsensitive]),
              let result = re.firstMatch(in:self,range:NSRange(startIndex...,in:self)) else { return [] }
        return (0..<result.numberOfRanges).map { index in
            Range(result.range(at:index),in:self).map { String(self[$0]) } ?? ""
        }
    }
    func leStrip(_ pattern:String, _ replacement:String = "") -> String {
        replacingOccurrences(of:pattern,with:replacement,options:[.regularExpression,.caseInsensitive])
    }
    var leTrim: String {
        trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，。；,;！!？?：:、")))
    }
    var leKey: String { lowercased().leStrip(#"[\s，。：“”「」『』【】《》‘’""，、？！]"#) }
    var leQuoted: String? {
        let values = leMatch(#"[「“『《"【]([^」”』》"】]+)[」”』》"】]"#)
        return values.count > 1 ? values[1] : nil
    }
}

struct LeTime {
    let now: Date
    var calendar: Calendar = .current
    static let number = #"[0-9零〇一二两三四五六七八九十百]+"#
    static func integer(_ value: String) -> Int? {
        if let value = Int(value) { return (0...9999).contains(value) ? value : nil }
        let digits: [Character:Int] = ["零":0,"〇":0,"一":1,"二":2,"两":2,"三":3,"四":4,"五":5,"六":6,"七":7,"八":8,"九":9]
        guard !value.isEmpty,value.count<=6 else { return nil }
        var result = 0, current: Int?
        for char in value {
            if let digit = digits[char] { current = (current ?? 0)*10+digit }
            else if char == "十" || char == "百" {
                result += (current ?? 1)*(char == "十" ? 10:100); current = nil
            } else { return nil }
        }
        return result + (current ?? 0)
    }
    static func duration(_ value: String) -> Int? {
        let s = value.leStrip(#"\s+"#)
        let half = s.leMatch("("+number+")个?半小时")
        if half.count == 2,let n = integer(half[1]) { return n*60+30 }
        if s.contains("半小时") { return 30 }
        let m = s.leMatch("("+number+")个?(小时|分钟|分种|min(?:utes?)?|刻钟|小时半|钟头|h)(半?)")
        guard m.count == 4,let n = integer(m[1]) else { return nil }
        if m[2] == "刻钟" { return n*15 }
        if m[2].leHas("小时","钟头","h") {
            let tail = s.components(separatedBy:m[0]).dropFirst().first ?? ""
            let minute = tail.leMatch("^("+number+")分")
            return n*60 + (m[3] == "半" ? 30 : minute.count > 1 ? integer(minute[1]) ?? 0 : 0)
        }
        return n
    }

    func resolve(_ input:String) throws -> Date? {
        let s = input.leStrip(#"\s+"#)
        let n = Self.number
        let relative = s.leMatch("(?:"+n+"个?(?:半小时|小时半|小时(?:"+n+"分钟?)?|分钟|分种|刻钟|钟头|mins?)|半小时)(?:以|之)?后")
        if let term = relative.first, let minutes = Self.duration(term) {
            guard minutes > 0 && minutes <= 525600 else { throw WorkspaceError.message("请指定一年内的提醒时间。") }
            return now.addingTimeInterval(Double(minutes*60))
        }
        var base = calendar.startOfDay(for:now)
        var specific = false
        let date = s.leMatch("(?:(\\d{4})[年/-])?("+n+")[月/-]("+n+")(日|号)?")
        let weekday = s.leMatch("(下下|下|本|这)?(?:周|星期|礼拜)([一二三四五六日天1-7])")
        if date.count == 5 {
            guard let month = Self.integer(date[2]),let day = Self.integer(date[3]),(1...12).contains(month),(1...31).contains(day) else { throw invalid }
            let year = Int(date[1]) ?? calendar.component(.year,from:now)
            guard var d = calendar.date(from:DateComponents(year:year,month:month,day:day)),calendar.component(.day,from:d)==day else { throw invalid }
            if date[1].isEmpty && d < base { d = calendar.date(byAdding:.year,value:1,to:d) ?? d }
            base = d; specific = true
        } else if weekday.count == 3 {
            let day = Self.integer(weekday[2]) ?? 7
            let current = (calendar.component(.weekday,from:now)+5)%7+1
            var offset = day-current + (weekday[1] == "下" ? 7 : weekday[1] == "下下" ? 14 : 0)
            if offset < 0 && weekday[1].isEmpty { offset += 7 }
            base = calendar.date(byAdding:.day,value:offset,to:base) ?? base
            specific = true
        } else {
            let offsets:[(String,Int)] = [("大后天",3),("后天",2),("明天",1),("明早",1),("明晚",1),("明日",1),("今天",0),("今晚",0),("今日",0)]
            if let pair = offsets.first(where:{s.contains($0.0)}) {
                base = calendar.date(byAdding:.day,value:pair.1,to:base) ?? base
                specific = true
            }
        }
        let clockText = s.leStrip("(下下|下|本|这)?(?:周|星期|礼拜)[一二三四五六日天1-7]"," ")
        let when = clockText.leMatch("(凌晨|早上|上午|中午|下午|晚上|傍晚|晚间|明晚|今晚|明早)?("+n+")(?:点|时|:|：)(半|一刻|三刻|"+n+")?分?")
        var hour:Int, minute=0
        if when.count == 4 {
            guard let h = Self.integer(when[2]) else { throw invalid }
            hour = h
            let period = when[1]
            if period.leHas("下午","晚","傍晚") && hour < 12 || period == "中午" && hour < 6 { hour += 12 }
            if period.leHas("凌晨","上午") && hour == 12 { hour = 0 }
            if when[3] == "半" { minute=30 }
            else if when[3] == "一刻" { minute=15 }
            else if when[3] == "三刻" { minute=45 }
            else if !when[3].isEmpty { guard let m = Self.integer(when[3]) else { throw invalid }; minute=m }
        } else if s.contains("下班前") { hour=17; minute=30 }
        else if s.contains("中午") { hour=12 }
        else if s.leHas("晚上","明晚","今晚","傍晚") { hour=19 }
        else if s.contains("下午") { hour=14 }
        else if specific || s.leHas("明早","上午","早上","每天","工作日") { hour=9 }
        else { return nil }
        guard (0...23).contains(hour),(0...59).contains(minute),
              var result = calendar.date(bySettingHour:hour,minute:minute,second:0,of:base) else { throw invalid }
        if !specific && result <= now { result = calendar.date(byAdding:.day,value:1,to:result) ?? result }
        if s.contains("工作日") {
            while calendar.isDateInWeekend(result) { result = calendar.date(byAdding:.day,value:1,to:result) ?? result.addingTimeInterval(86400) }
        }
        if result <= now && s.leHas("每周","每星期") {
            result = calendar.date(byAdding:.day,value:7,to:result) ?? result
        }
        guard result > now else { throw WorkspaceError.message("这个时间已经过去了，请换一个时间。") }
        return result
    }
    private var invalid: WorkspaceError { .message("日期或时间无效，请写成「明天上午十点」或「12月25日 14:30」。") }
}
