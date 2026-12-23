import AppKit
import XCTest
@testable import HappyLauncher

final class LauncherThemeTests: XCTestCase {
    @MainActor func testRestoresSelectionAndRespectsLegacyStartScreen() throws {
        let suite = "ThemeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LauncherTheme.saved(in: defaults), .midnight)
        defaults.set(true, forKey: "startScreenDark")
        XCTAssertEqual(LauncherTheme.saved(in: defaults), .midnight)
        defaults.set(false, forKey: "startScreenDark")
        let settings = ThemePreferences(defaults: defaults)
        XCTAssertEqual(settings.selection, .mist)
        for choice in LauncherTheme.allCases {
            settings.select(choice)
            XCTAssertEqual(ThemePreferences(defaults: defaults).selection, choice)
            XCTAssertEqual(choice.alternate.alternate, choice)
            XCTAssertNotEqual(choice.scheme, choice.alternate.scheme)
        }
        defaults.set("unknown", forKey: LauncherTheme.preferenceKey)
        XCTAssertEqual(LauncherTheme.saved(in: defaults), .mist)
    }

    func testAccentContrastOnPlayerAndCardSurfaces() throws {
        func luminance(_ color: NSColor) throws -> Double {
            let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            func linear(_ v: Double) -> Double {
                v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        for theme in LauncherTheme.allCases {
            let accent = try luminance(theme.accent)
            for color in [theme.canvas, theme.panel] {
                let base = try luminance(color)
                XCTAssertGreaterThanOrEqual((max(accent, base) + 0.05) / (min(accent, base) + 0.05), 4.5)
            }
        }
    }
}
