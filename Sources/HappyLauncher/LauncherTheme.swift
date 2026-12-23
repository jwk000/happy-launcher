import AppKit
import SwiftUI

enum LauncherTheme: String, CaseIterable {
    case midnight, mist

    var title: String { self == .midnight ? "午夜薄荷" : "晨雾青" }
    var symbol: String { self == .midnight ? "moon.stars.fill" : "sun.max.fill" }
    var scheme: ColorScheme { self == .midnight ? .dark : .light }
    var alternate: Self { self == .midnight ? .mist : .midnight }

    static let preferenceKey = "launcher.theme"
    static func saved(in defaults: UserDefaults) -> Self {
        if let name = defaults.string(forKey: preferenceKey), let theme = Self(rawValue: name) {
            return theme
        }
        return (defaults.object(forKey: "startScreenDark") as? Bool) == false ? .mist : .midnight
    }

    // Keep the original player palette for the dark theme.
    var canvas: NSColor {
        self == .midnight ? NSColor(srgbRed: 0.045, green: 0.062, blue: 0.10, alpha: 1)
                          : NSColor(srgbRed: 0.958, green: 0.977, blue: 0.988, alpha: 1)
    }
    var accent: NSColor {
        self == .midnight ? NSColor(srgbRed: 0.43, green: 0.98, blue: 0.81, alpha: 1)
                          : NSColor(srgbRed: 0.0, green: 0.35, blue: 0.30, alpha: 1)
    }
    var lilac: NSColor {
        self == .midnight ? NSColor(srgbRed: 0.68, green: 0.61, blue: 1, alpha: 1)
                          : NSColor(srgbRed: 0.36, green: 0.27, blue: 0.69, alpha: 1)
    }
    var panel: NSColor {
        self == .midnight ? NSColor(srgbRed: 0.111, green: 0.145, blue: 0.204, alpha: 1) : .white
    }
}

// Every hosting view observes the same selection. Changing appearance keeps
// window identity, focus, drafts and playback state intact.
@MainActor @Observable
final class ThemePreferences {
    static let shared = ThemePreferences()
    private let defaults: UserDefaults
    private(set) var selection: LauncherTheme

    init(defaults: UserDefaults = VaultPreferences.current) {
        self.defaults = defaults
        selection = .saved(in: defaults)
    }

    func select(_ theme: LauncherTheme) {
        selection = theme
        defaults.set(theme.rawValue, forKey: LauncherTheme.preferenceKey)
    }
}

extension Color {
    private static func themed(_ color: @escaping @Sendable (LauncherTheme) -> NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            color(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .midnight : .mist)
        })
    }

    static let launcherAccent = themed { $0.accent }
    static let launcherLilac = themed { $0.lilac }
    static let launcherPanel = themed { $0.panel }
    static let onLauncherAccent = themed { $0 == .midnight ? $0.canvas : .white }
    static let launcherLine = Color.primary.opacity(0.12)
}

struct LauncherBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        let theme: LauncherTheme = dark ? .midnight : .mist
        GeometryReader { geo in
            ZStack {
                Color(nsColor: theme.canvas)
                RadialGradient(colors: [Color(nsColor: theme.accent).opacity(dark ? 0.22 : 0.13), .clear],
                               center: .init(x: 0.18, y: 0.36), startRadius: 0, endRadius: geo.size.width * 0.5)
                RadialGradient(colors: [Color(nsColor: theme.lilac).opacity(dark ? 0.21 : 0.13), .clear],
                               center: .init(x: 0.85, y: 0.8), startRadius: 0, endRadius: geo.size.width * 0.65)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct LauncherAppearance: ViewModifier {
    func body(content: Content) -> some View {
        let theme = ThemePreferences.shared.selection
        content
            .tint(Color.launcherAccent)
            .environment(\.colorScheme, theme.scheme)
            .preferredColorScheme(theme.scheme)
    }
}

extension View {
    func launcherTheme() -> some View { modifier(LauncherAppearance()) }

    func launcherPresentation() -> some View {
        scrollContentBackground(.hidden)
            .background(LauncherBackdrop().ignoresSafeArea())
            .launcherTheme()
    }

    func launcherCard(radius: CGFloat = 14) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Color.launcherPanel.opacity(0.76), in: shape)
            .overlay(shape.strokeBorder(Color.launcherLine).allowsHitTesting(false))
    }

    func launcherPanel(radius: CGFloat = 18) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(LauncherBackdrop().clipShape(shape))
            .overlay(shape.strokeBorder(Color.launcherLine).allowsHitTesting(false))
    }
}

struct LauncherHeading: View {
    let title: String
    let icon: String
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.launcherAccent)
                .frame(width: 30, height: 30)
                .background(Color.launcherAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            Text(title).font(.system(size: 18, weight: .bold)).lineLimit(1)
        }.fixedSize().accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

struct LauncherActionStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        let large = !compact && (size == .large || size == .extraLarge)
        let small = size == .mini || size == .small
        configuration.label
            .font(compact ? .system(size: 12, weight: .semibold) : nil)
            .fontWeight(.semibold)
            .foregroundStyle(Color.onLauncherAccent)
            .padding(.horizontal, compact ? 12 : large ? 17 : small ? 9 : 12)
            .padding(.vertical, compact ? 0 : large ? 8 : small ? 3 : 5)
            .frame(height: compact ? 27 : nil)
            .background(Color.launcherAccent, in: Capsule())
            .contentShape(Capsule())
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.72 : 1)
    }
}

struct ThemeSwitch: View {
    var compact = true
    @State private var hovering = false
    var body: some View {
        let current = ThemePreferences.shared.selection
        let next = current.alternate
        let hint = "切换到「\(next.title)」主题"
        Button { ThemePreferences.shared.select(next) } label: {
            HStack(spacing: 8) {
                Image(systemName: compact ? next.symbol : current.symbol)
                if !compact {
                    Text(current.title)
                    Spacer()
                    Image(systemName: "arrow.left.arrow.right").font(.caption)
                }
            }
            .foregroundStyle(Color.launcherAccent)
            .padding(.horizontal, compact ? 0 : 12)
            .frame(width: compact ? 34 : nil, height: 32)
            .background(Color.launcherAccent.opacity(hovering ? 0.19 : 0.1), in: Capsule())
            .contentShape(Capsule())
        }.buttonStyle(.plain).help(hint).accessibilityLabel(hint)
            .onHover { hovering = $0 }
    }
}

struct ThemeChooser: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach(LauncherTheme.allCases, id: \.self) { theme in
                let active = theme == ThemePreferences.shared.selection
                let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                Button { ThemePreferences.shared.select(theme) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: theme.symbol).font(.title2)
                        Text(theme.title).font(.headline)
                        Spacer()
                        Image(systemName: active ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                    }
                    .padding(18)
                    .foregroundStyle(Color(nsColor: theme.accent))
                    .background(LauncherBackdrop().environment(\.colorScheme, theme.scheme).clipShape(shape))
                    .overlay(shape.strokeBorder(active ? Color.launcherAccent : .launcherLine, lineWidth: active ? 2 : 1))
                    .contentShape(shape)
                }.buttonStyle(.plain).accessibilityLabel(theme.title)
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}
