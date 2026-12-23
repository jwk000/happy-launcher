import AppKit
import Carbon.HIToolbox
import XCTest
@testable import HappyLauncher

final class DictationShortcutTests: XCTestCase {
    func testVersionLabel() {
        XCTAssertEqual(AppVersion.displayString(info: ["CFBundleShortVersionString": "2.9.1", "CFBundleVersion": "24"]), "v2.9.1 (24)")
        XCTAssertEqual(AppVersion.displayString(info: ["CFBundleShortVersionString": "3.0"]), "v3.0")
        XCTAssertEqual(AppVersion.displayString(info: [:]), "开发版")
    }

    func testCustomAndLegacyShortcuts() throws {
        let domain = "DictationTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), .controlOptionV)
        for (saved, expected) in [("controlOptionV", DictationShortcut.controlOptionV),
                                  ("controlShiftV", .controlShiftV), ("disabled", .disabled),
                                  ("999:0", .controlOptionV), ("8:0", .controlOptionV)] {
            prefs.set(saved, forKey: "dictationShortcut")
            XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), expected)
        }
        let key = try XCTUnwrap(DictationShortcut.capture(keyCode: UInt16(kVK_ANSI_K), flags: [.option, .shift, .command, .capsLock]))
        XCTAssertEqual(key.title, "⌥ ⇧ ⌘ K")
        prefs.set(key.rawValue, forKey: "dictationShortcut")
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), key)
        for flags: NSEvent.ModifierFlags in [[], .shift, .command, .capsLock] {
            XCTAssertNil(DictationShortcut.capture(keyCode: UInt16(kVK_ANSI_V), flags: flags))
        }
        XCTAssertNil(DictationShortcut.capture(keyCode: UInt16(kVK_Escape), flags: .control))
    }

    @MainActor func testConflictKeepsWorkingShortcutAndPreference() throws {
        let domain = "DictationTests-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let hotKey = GlobalHotKey(defaults: prefs)
        defer { hotKey.stop() }
        let key = try XCTUnwrap(DictationShortcut.capture(keyCode: UInt16(kVK_ANSI_J), flags: [.control, .option, .shift, .command]))
        hotKey.registerDictation(key)
        XCTAssertTrue(hotKey.dictationActive, hotKey.dictationError)
        hotKey.register(.controlOptionSpace)
        XCTAssertTrue(hotKey.errorMessage.isEmpty, hotKey.errorMessage)
        let space = try XCTUnwrap(DictationShortcut.capture(keyCode: UInt16(kVK_Space), flags: [.control, .option]))
        hotKey.registerDictation(space)
        XCTAssertFalse(hotKey.dictationError.isEmpty)
        XCTAssertTrue(hotKey.dictationActive)
        XCTAssertEqual(hotKey.dictationChoice, key)
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), key)
        hotKey.register(.disabled)
        hotKey.registerDictation(space)
        XCTAssertTrue(hotKey.dictationError.isEmpty, hotKey.dictationError)
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), space)
        hotKey.register(.controlOptionSpace)
        XCTAssertFalse(hotKey.errorMessage.isEmpty)
        XCTAssertEqual(hotKey.choice, .disabled)
        hotKey.registerDictation(.disabled)
        XCTAssertFalse(hotKey.dictationActive)
        XCTAssertEqual(DictationShortcut.startupChoice(in: prefs), .disabled)
    }

    @MainActor func testDictationHasManagementPageAndCanSaveNoteWithoutCard() throws {
        let registry = FeatureRegistry.builtins()
        XCTAssertEqual(registry.features.filter { $0.id == .dictation }.count, 1)
        XCTAssertEqual(registry.cards["dictation"]?.section, .dictation)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let cards = store.data.cards
        let id = store.createNote(title: "会议记录", text: "会议记录\n明天跟进")
        XCTAssertTrue(store.flush())
        let saved = WorkspaceStore(directory: root).data
        XCTAssertEqual(saved.notes.first?.id, id)
        XCTAssertEqual(saved.notes.first?.text, "会议记录\n明天跟进")
        XCTAssertEqual(saved.cards, cards)
    }
}
