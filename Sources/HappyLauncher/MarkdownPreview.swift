import SwiftUI

struct MarkdownPreview: View {
    enum Block: Equatable, Sendable {
        case text(AttributedString)
        case mermaid(String)
    }

    let source: String
    @State private var blocks: [Block] = []
    @State private var diagrams: [Int: Result<NSImage, Error>] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(blocks.indices, id: \.self) { index in
                    switch blocks[index] {
                    case .text(let text):
                        Text(text).textSelection(.enabled)
                    case .mermaid(let code):
                        switch diagrams[index] {
                        case .success(let image):
                            DiagramImage(image: image, source: code)
                        case .failure(let error):
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Mermaid 图表未生成", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                                Text(error.localizedDescription).font(.caption)
                                Text(code).font(.system(.caption, design: .monospaced))
                            }.textSelection(.enabled)
                        case nil:
                            ProgressView("正在生成图表…").controlSize(.small)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .background(Color.launcherPanel.opacity(0.65))
        .task(id: source) {
            let parsed = await Task.detached(priority: .userInitiated) { [source] in Self.parse(source) }.value
            guard !Task.isCancelled else { return }
            diagrams = [:]
            blocks = parsed
            var renderer: MermaidRenderer?
            for (index, block) in parsed.enumerated() {
                guard case .mermaid(let code) = block else { continue }
                guard !Task.isCancelled else { return }
                let current = renderer ?? MermaidRenderer()
                renderer = current
                do {
                    let image = try await current.render(code)
                    if !Task.isCancelled { diagrams[index] = .success(image) }
                } catch {
                    if !Task.isCancelled { diagrams[index] = .failure(error) }
                }
            }
        }
    }

    // Use Markdown's code-block metadata so inline examples and nested fences stay literal.
    nonisolated static func parse(_ source: String) -> [Block] {
        guard source.utf16.count <= JSONDocument.maximumLength,
              let parsed = try? AttributedString(markdown: source) else { return [.text(AttributedString(source))] }
        var blocks: [Block] = []
        var result = AttributedString()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            var block = AttributedString(parsed[range])
            var marker = ""
            var ordered = false
            var isMermaid = false
            for component in (intent?.components ?? []).reversed() {
                switch component.kind {
                case .header(let level):
                    block.font = level == 1 ? .title.bold() : level == 2 ? .title2.bold() : .headline
                case .codeBlock(let language):
                    isMermaid = language?.lowercased() == "mermaid"
                    block.font = .system(.body, design: .monospaced)
                case .blockQuote:
                    marker += "▏ "
                    block.foregroundColor = .secondary
                case .orderedList: ordered = true
                case .unorderedList: ordered = false
                case .listItem(let index): marker += ordered ? "\(index). " : "• "
                default: break
                }
            }
            if isMermaid {
                if !result.characters.isEmpty { blocks.append(.text(result)) }
                blocks.append(.mermaid(String(block.characters)))
                result = AttributedString()
                continue
            }
            if !result.characters.isEmpty { result += AttributedString(marker.isEmpty ? "\n\n" : "\n") }
            result += AttributedString(marker)
            result += block
        }
        if !result.characters.isEmpty { blocks.append(.text(result)) }
        return blocks
    }
}

private struct DiagramImage: View {
    let image: NSImage
    let source: String
    @State private var enlarged = false

    var body: some View {
        Button { enlarged = true } label: {
            Image(nsImage: image).resizable().scaledToFit()
                .frame(maxWidth: image.size.width)
                .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("点击放大图表")
        .accessibilityLabel("放大 Mermaid 图表")
        .accessibilityValue(source)
        .popover(isPresented: $enlarged) {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image).padding(12)
            }
            .frame(width: min(820, image.size.width + 24), height: min(580, image.size.height + 24))
            .background(.white)
        }
    }
}
