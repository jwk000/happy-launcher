import Foundation

enum OnlineTranslation {
    static let consentKey = "translation.allowMyMemory"
    static func code(_ language: TranslationLanguage) -> String {
        switch language {
        case .chinese: "zh-CN"
        case .traditional: "zh-TW"
        default: language.rawValue
        }
    }

    // MyMemory limits q to 500 UTF-8 bytes. Prefer sentence or word boundaries.
    static func chunks(_ line: String) throws -> [String] {
        var rest = line[...], parts: [String] = []
        while !rest.isEmpty {
            var bytes = 0, end = rest.startIndex, boundary: String.Index?
            for char in rest {
                bytes += char.utf8.count
                if bytes > 500 { break }
                end = rest.index(after: end)
                if char.isWhitespace || "。！？.!?；".contains(char) { boundary = end }
            }
            guard end != rest.startIndex else { throw WorkspaceError.message("单个字符过长，无法在线翻译。") }
            if end != rest.endIndex, let boundary { end = boundary }
            parts.append(String(rest[..<end]))
            rest = rest[end...]
        }
        return parts
    }

    static func request(_ text: String, from: TranslationLanguage, to: TranslationLanguage) -> URLRequest {
        var url = URLComponents(string: "https://api.mymemory.translated.net/get")!
        url.queryItems = [URLQueryItem(name: "q", value: text),
                          URLQueryItem(name: "langpair", value: code(from) + "|" + code(to))]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return URLRequest(url: url.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    }

    static func decode(_ data: Data, status: Int) throws -> String {
        struct Reply: Decodable {
            struct Content: Decodable { let translatedText: String? }
            let responseStatus: Int?
            let quotaFinished: Bool?
            let responseData: Content?
        }
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        if status == 429 || reply?.quotaFinished == true || reply?.responseStatus == 429 {
            throw WorkspaceError.message("MyMemory 在线额度已用完。请稍后重试，或安装对应的离线包。")
        }
        guard status == 200, reply?.responseStatus == 200, let result = reply?.responseData?.translatedText,
              !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError.message("在线翻译暂不可用，请检查语言方向或稍后重试。")
        }
        return result
    }

    static func translate(_ job: QuickTranslation.Request) async throws -> String {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var output = [String]()
        for line in job.text.components(separatedBy: "\n") {
            var result = ""
            for part in try chunks(line) {
                try Task.checkCancellation()
                let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { result += part; continue }
                let (data, response) = try await Privacy.send(request(trimmed, from: job.source, to: job.target),
                                                              via: session, service: .translation)
                let text = try decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
                if !result.isEmpty && !result.hasSuffix(" ") && ![.chinese, .traditional, .japanese].contains(job.target) {
                    result += " "
                }
                result += text
            }
            output.append(result)
        }
        return output.joined(separator: "\n")
    }
}
