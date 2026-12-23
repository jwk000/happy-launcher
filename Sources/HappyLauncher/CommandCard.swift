import AppKit
import SwiftUI

struct CommandCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var commands: LauncherViewModel

    var body: some View {
        if let command = commands.commands.first(where: { $0.id == card.sourceID }) {
            let output = commands.output(for: command.id)
            VStack(alignment: .leading, spacing: 8) {
                Text(command.description ?? command.resolvedKind.title)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(card.size.showsDetails ? 2 : 1)
                if card.size.showsDetails {
                    CommandText(text: command.cardContent, followOutput: false)
                        .accessibilityLabel("命令内容")
                        .padding(8)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                } else {
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Button(commands.needsRunForm(command) ? "运行…" : "运行", systemImage: "play.fill") {
                        model.run(command, fromCard: card.id)
                    }.buttonStyle(LauncherActionStyle(compact: true)).disabled(commands.isRunning)
                    Button { model.copy(command.cardContent) } label: {
                        Image(systemName: "doc.on.doc").frame(width: 26, height: 26)
                    }.buttonStyle(.plain).help("复制命令")
                    Spacer(minLength: 0)
                    if output?.running == true { CancelCommandButton(commands: commands) }
                    if output != nil {
                        Button("输出", systemImage: "terminal") { commands.showOutput(on: card.id) }
                            .buttonStyle(.borderless).help("翻到背面查看输出")
                    }
                }.padding(.trailing, 8)
            }
        } else { MissingCardView() }
    }
}

private struct CancelCommandButton: View {
    @ObservedObject var commands: LauncherViewModel
    var body: some View {
        Button(commands.cancellationRequested ? "取消中…" : "取消") { commands.cancelRun() }
            .controlSize(.small).disabled(commands.cancellationRequested)
    }
}

struct CommandCardFaces: ViewModifier {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var commands: LauncherViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let output = commands.output(for: card.sourceID)
        let showing = output != nil && commands.outputCardIDs.contains(card.id)
        content
            .modifier(TileFlip(progress: showing ? 1 : 0) {
                if let output {
                    CommandOutputFace(card: card, output: output, model: model, commands: commands)
                }
            })
            .animation(reduceMotion ? nil : .timingCurve(0.32, 0, 0.22, 1, duration: 0.48), value: showing)
    }
}

// Switch the visible face edge-on so the text never appears mirrored.
private struct TileFlip<Back: View>: AnimatableModifier {
    nonisolated var progress: Double
    @ViewBuilder var back: () -> Back
    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let front = progress < 0.5
        let angle = (front ? -progress : 1 - progress) * 180
        ZStack {
            if front { content.transition(.identity) }
            else { back().transition(.identity) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .rotation3DEffect(.degrees(angle), axis: (x: 1, y: 0, z: 0), perspective: 0.20)
        .scaleEffect(1 - 0.055 * sin(progress * .pi))
        .allowsHitTesting(progress == 0 || progress == 1)
    }
}

private struct CommandOutputFace: View {
    let card: CardPlacement
    let output: CommandOutput
    @ObservedObject var model: LauncherModel
    @ObservedObject var commands: LauncherViewModel

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill").foregroundStyle(Color.launcherAccent)
                Text(model.title(for: card)).font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                if output.running { CancelCommandButton(commands: commands) }
                Button { model.copy(output.text) } label: {
                    Image(systemName: "doc.on.doc").frame(width: 22, height: 24)
                }.buttonStyle(.plain).help("复制输出").disabled(output.text.isEmpty)
                Button("收回", systemImage: "arrow.uturn.backward") {
                    commands.hideOutput(on: card.id)
                }.buttonStyle(LauncherActionStyle(compact: true)).fixedSize()
            }
            CommandText(text: output.text, followOutput: true)
                .accessibilityLabel("运行输出")
                .padding(6)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 6) {
                if output.running { ProgressView().controlSize(.mini) }
                Text(output.status).font(.caption).lineLimit(1).help(output.status)
            }.foregroundStyle(.secondary)
        }
        .padding(card.size == .medium ? 12 : 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(Color.launcherPanel)
            .shadow(color: .black.opacity(0.1), radius: 8, y: 3))
        .overlay(shape.strokeBorder(Color.launcherAccent.opacity(0.4), lineWidth: 1))
    }
}

// Native text scrolling keeps long logs selectable. Follow new output only while at the bottom.
private struct CommandText: NSViewRepresentable {
    let text: String
    let followOutput: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.drawsBackground = false
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.textColor = .labelColor
            view.textContainer?.widthTracksTextView = true
            view.isHorizontallyResizable = false
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let atBottom = view.visibleRect.maxY >= view.bounds.maxY - 2
        let previous = view.string
        if followOutput, !previous.isEmpty, text.utf8.starts(with: previous.utf8), let storage = view.textStorage {
            storage.replaceCharacters(in: NSRange(location: storage.length, length: 0),
                                      with: (text as NSString).substring(from: storage.length))
        } else {
            view.string = text
        }
        if followOutput && (previous.isEmpty || atBottom) { view.scrollToEndOfDocument(nil) }
    }
}
