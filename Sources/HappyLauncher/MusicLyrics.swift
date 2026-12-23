import Foundation

struct LyricLine: Equatable, Sendable {
    var start: Double
    var end: Double?
    var text: String
}

struct MusicLyrics: Equatable, Sendable {
    enum Format: String, CaseIterable { case lrc, srt }
    var lines: [LyricLine]

    static func read(_ url: URL) throws -> MusicLyrics {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= 4_000_000 else { throw WorkspaceError.message("歌词文件过大。") }
        let utf16 = data.starts(with: [255, 254]) || data.starts(with: [254, 255])
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let text = String(data: data, encoding: utf16 ? .utf16 : .utf8) ?? String(data: data, encoding: gb)
        else { throw WorkspaceError.message("无法读取歌词编码，请另存为 UTF-8。") }
        return try parse(text)
    }

    static func parse(_ text: String) throws -> MusicLyrics {
        let source = text.replacingOccurrences(of: "\u{feff}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = [LyricLine]()
        if source.contains("-->") {
            let rows = source.components(separatedBy: "\n")
            var i = 0
            while i < rows.count {
                let times = rows[i].components(separatedBy: "-->")
                i += 1
                guard times.count == 2, let start = seconds(times[0]), let end = seconds(times[1]), end > start else { continue }
                var words = [String]()
                while i < rows.count, !rows[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    words.append(rows[i])
                    i += 1
                }
                if !words.isEmpty { lines.append(LyricLine(start: start, end: end, text: words.joined(separator: "\n"))) }
            }
        } else {
            var offset = 0.0
            for row in source.split(separator: "\n") {
                var rest = row.trimmingCharacters(in: .whitespaces)[...]
                var times = [Double]()
                while rest.first == "[", let close = rest.firstIndex(of: "]") {
                    let tag = String(rest[rest.index(after: rest.startIndex)..<close])
                    if let time = seconds(tag) { times.append(time) }
                    else if tag.lowercased().hasPrefix("offset:"), let ms = Int(tag.dropFirst(7)), ms.magnitude <= 86_400_000 {
                        // Positive LRC offset displays lyrics earlier.
                        offset = Double(ms) / 1000
                    } else { break }
                    rest = rest[rest.index(after: close)...].drop(while: \.isWhitespace)
                }
                for time in times { lines.append(LyricLine(start: time, text: String(rest))) }
            }
            for i in lines.indices { lines[i].start = max(0, lines[i].start - offset) }
        }
        guard lines.contains(where: { !$0.text.isEmpty }) else {
            throw WorkspaceError.message("未找到带时间的歌词。请加载 LRC 或 SRT 文件。")
        }
        var merged = [LyricLine]()
        for line in lines.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, line.start == last.start {
                if !line.text.isEmpty {
                    merged[merged.count - 1].text = [last.text, line.text].filter { !$0.isEmpty }.joined(separator: "\n")
                }
            } else { merged.append(line) }
        }
        return MusicLyrics(lines: merged)
    }

    private static func seconds(_ raw: String) -> Double? {
        let parts = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), let min = Int(parts[parts.count - 2]), (0...99999).contains(min),
              let sec = Double(parts.last!), (0..<60).contains(sec) else { return nil }
        let hour = parts.count == 3 ? Int(parts[0]) : 0
        guard let hour, (0...9999).contains(hour) else { return nil }
        return Double(hour * 3600 + min * 60) + sec
    }

    func index(at time: Double) -> Int? {
        var lower = 0, upper = lines.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if lines[mid].start <= time { lower = mid + 1 } else { upper = mid }
        }
        guard lower > 0, time < (lines[lower - 1].end ?? .infinity), !lines[lower - 1].text.isEmpty else { return nil }
        return lower - 1
    }

    static func stamp(_ seconds: Double, _ format: Format) -> String {
        let ms = Int((seconds * 1000).rounded())
        switch format {
        case .lrc: return String(format: "[%02d:%02d.%03d]", ms / 60000, ms / 1000 % 60, ms % 1000)
        case .srt: return String(format: "%02d:%02d:%02d,%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
        }
    }

    func render(_ format: Format, duration: Double) -> String {
        var result = ""
        var number = 0
        for (i, line) in lines.enumerated() {
            let next = i + 1 < lines.count ? lines[i + 1].start : duration
            let start = Self.stamp(line.start, format)
            switch format {
            case .lrc:
                for row in line.text.components(separatedBy: "\n") { result += start + row + "\n" }
                if let end = line.end, end < next { result += Self.stamp(end, format) + "\n" }
            case .srt:
                guard !line.text.isEmpty else { continue }
                number += 1
                let end = line.end ?? (next > line.start ? next : line.start + 3)
                result += "\(number)\n\(start) --> \(Self.stamp(end, format))\n\(line.text)\n\n"
            }
        }
        return result
    }
}
