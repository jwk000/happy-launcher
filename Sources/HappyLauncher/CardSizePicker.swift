import SwiftUI

private extension CardSize {
    var label: String {
        switch self {
        case .medium: "横向卡片"
        case .large: "方形卡片"
        case .extraLarge: "宽幅卡片"
        case .doubleExtraLarge: "加高宽幅卡片"
        }
    }

    var glyph: CGSize {
        switch self {
        case .medium: CGSize(width: 12, height: 8)
        case .large: CGSize(width: 12, height: 12)
        case .extraLarge: CGSize(width: 18, height: 12)
        case .doubleExtraLarge: CGSize(width: 18, height: 17)
        }
    }
}

struct CardSizePicker: View {
    let selection: CardSize
    let select: (CardSize) -> Void
    @State private var hovered: CardSize?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(CardSize.allCases, id: \.self) { size in
                let active = selection == size
                Button {
                    if !active { select(size) }
                } label: {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(active ? Color.launcherAccent : .clear)
                        .strokeBorder(active ? Color.launcherAccent : .primary.opacity(0.65), lineWidth: 1.3)
                        .frame(width: size.glyph.width, height: size.glyph.height)
                        .frame(width: 24, height: 24)
                        .background {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(active ? Color.launcherAccent.opacity(0.16) : .primary.opacity(hovered == size ? 0.09 : 0))
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in hovered = inside ? size : nil }
                .help(size.label)
                .accessibilityLabel(size.label)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("卡片尺寸")
    }
}
