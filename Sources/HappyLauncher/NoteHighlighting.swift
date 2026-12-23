import Foundation

// Ranges refer to the original UTF-16 buffer, including Markdown delimiters and YAML comments.
struct NoteHighlighting: Sendable {
    enum Style: Sendable { case key, string, number, literal, comment }
    struct Span: Sendable {
        let range: NSRange
        let style: Style
    }
    var spans: [Span] = []
    let status: String

    init(_ text: String, mode: NoteMode) {
        guard text.utf16.count <= JSONDocument.maximumLength else {
            status = "内容超过 256K，已暂停分析，原文仍可编辑保存"
            return
        }
        if mode == .json {
            let document = JSONDocument(text)
            status = document.status(in: text)
            spans = document.tokens.compactMap { token in
                let style: Style
                switch token.style {
                case .key: style = .key
                case .string: style = .string
                case .number: style = .number
                case .literal: style = .literal
                case .punctuation: return nil
                }
                return Span(range: token.range, style: style)
            }
            return
        }

        status = "\(text.count) 字符 · 自动保存"
        let pattern = mode == .markdown ? Self.markdown : Self.yaml
        let styles: [Style] = mode == .markdown
            ? [.key, .literal, .string, .key, .literal]
            : [.comment, .key, .string, .literal, .number, .literal]
        let range = NSRange(location: 0, length: text.utf16.count)
        var highlights: [Span] = []
        pattern.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match else { return }
            for (index, style) in styles.enumerated() {
                let token = match.range(at: index + 1)
                if token.location != NSNotFound {
                    highlights.append(Span(range: token, style: style))
                    break
                }
            }
        }
        spans = highlights
    }

    // Match whole quoted scalars before looking for comments inside them.
    private static let yaml = try! NSRegularExpression(pattern: #"""
        (?xm)
          ((?<!\S)\x23[^\r\n]*)
        | ^[\t\x20]*(?:-[\t\x20]+)?("[^"\r\n]*"|'[^'\r\n]*'|[^\s:\x23][^:\r\n]*?)(?=:(?:\s|$))
        | ("(?:[^"\\\r\n]|\\.)*"|'(?:[^'\r\n]|'')*')
        | (?<![\w.-])((?i:true|false|null)|~)(?=[\s,\]}]|$)
        | (?<![\w.-])([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)(?=[\s,\]}]|$)
        | ^[\t\x20]*(-|---|\.\.\.)(?=\s|$)
        """#)

    private static let markdown = try! NSRegularExpression(pattern: #"""
        (?xm)
          ^[\x20]{0,3}(\x23{1,6}(?:[\t\x20]+[^\r\n]*|$))
        | ^[\t\x20]*([-+*]|\d+\.|>)(?=\s|$)
        | (^`{3,}[^\r\n]*|`[^`\r\n]+`)
        | (\*\*[^*\r\n]+\*\*|__[^_\r\n]+__)
        | (\[[^\[\]\r\n]*\]\([^)\r\n]*\))
        """#)
}
