import AppKit
import XCTest
@testable import HappyLauncher

final class TranslationPackagesTests: XCTestCase {
    @MainActor private func isolated() throws -> QuickTranslation {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "TranslationTest-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        return QuickTranslation(directory: directory, preferences: prefs)
    }

    @MainActor func testNoPackageWaitsForPermissionWithoutInstallation() throws {
        let desk = try isolated()
        XCTAssertNotNil(TranslationPack.installer)
        XCTAssertEqual(desk.packages.installedCount, 0)
        desk.input = "明天见。"
        desk.start(on: .panel)
        XCTAssertTrue(desk.needsPermission)
        XCTAssertFalse(desk.runningOffline)
        XCTAssertFalse(FileManager.default.fileExists(atPath: desk.packages.directory.path))
        desk.cancel()
        XCTAssertNil(desk.request)
        desk.input = "验证码是 123456"
        desk.start(on: .page)
        XCTAssertFalse(desk.needsPermission)
        XCTAssertNil(desk.request)
        XCTAssertTrue(desk.message.contains("敏感"))
    }

    @MainActor func testIncompletePackageNeverSilentlyFallsBackToNetwork() throws {
        let desk = try isolated()
        try FileManager.default.createDirectory(at: TranslationPack.toEnglish.folder(in: desk.packages.directory),
                                                withIntermediateDirectories: true)
        desk.input = "这是一句测试。"
        desk.start(on: .panel)
        XCTAssertEqual(desk.packages.states[.toEnglish], .incomplete)
        XCTAssertNil(desk.request)
        XCTAssertFalse(desk.needsPermission)
        XCTAssertTrue(desk.message.contains("修复"))
        desk.input = "We will meet at ten tomorrow morning."
        desk.start(on: .page)
        XCTAssertTrue(desk.needsPermission)
        XCTAssertEqual(desk.packages.states[.toChinese], .absent)
        desk.cancel()
    }

    func testProviderEncodingLimitAndFailures() throws {
        let text = "C++ & 100% #语句🧩。"
        let url = try XCTUnwrap(OnlineTranslation.request(text, from: .chinese, to: .english).url)
        XCTAssertEqual(url.host, "api.mymemory.translated.net")
        XCTAssertTrue(url.absoluteString.contains("C%2B%2B"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, text)
        let passage = String(repeating: text, count: 100)
        let pieces = try OnlineTranslation.chunks(passage)
        XCTAssertEqual(pieces.joined(), passage)
        XCTAssertTrue(pieces.allSatisfy { $0.utf8.count <= 500 })
        let result = Data(#"{"responseStatus":200,"responseData":{"translatedText":"hello"}}"#.utf8)
        XCTAssertEqual(try OnlineTranslation.decode(result, status: 200), "hello")
        XCTAssertThrowsError(try OnlineTranslation.decode(result, status: 429))
        XCTAssertThrowsError(try OnlineTranslation.decode(Data("{}".utf8), status: 200))
        let prefs = try XCTUnwrap(UserDefaults(suiteName: "TranslationPrivacyTest"))
        defer { prefs.removePersistentDomain(forName: "TranslationPrivacyTest") }
        prefs.set(true, forKey: Privacy.mode)
        XCTAssertThrowsError(try Privacy.check(.translation, defaults: prefs))
    }

    @MainActor func testLiveSelectedPackAndOnlineDirection() async throws {
        guard ProcessInfo.processInfo.environment["HAPPY_TEST_PACK_INSTALL"] == "1" else {
            throw XCTSkip("Opt in to download one pack and translate fixed examples online")
        }
        let desk = try isolated()
        let packs = desk.packages
        func waitForResult() async throws {
            for _ in 0..<350 {
                if desk.request == nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertFalse(desk.output.isEmpty, desk.message)
        }
        packs.install(.toChinese)
        packs.cancel()
        while packs.installing != nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(packs.installedCount, 0)
        packs.install(.toEnglish)
        while packs.installing != nil { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertEqual(packs.states[.toEnglish], .installed, packs.message)
        XCTAssertEqual(packs.states[.toChinese], .absent)
        desk.input = "我们明天上午十点开会。"
        desk.start(on: .panel)
        XCTAssertTrue(desk.runningOffline)
        try await waitForResult()
        XCTAssertTrue(desk.usedOfflineModel)
        XCTAssertTrue(desk.output.contains("tomorrow"))
        desk.input = "We will meet at ten tomorrow morning."
        desk.start(on: .panel)
        XCTAssertTrue(desk.needsPermission)
        desk.allowOnline(remember: false)
        try await waitForResult()
        XCTAssertFalse(desk.usedOfflineModel)
        XCTAssertTrue(desk.output.contains("明天"))
        packs.remove(.toEnglish)
        XCTAssertEqual(packs.installedCount, 0)
        desk.input = "我们明天上午十点开会。"
        desk.start(on: .page)
        XCTAssertTrue(desk.needsPermission)
        desk.allowOnline(remember: true)
        try await waitForResult()
        XCTAssertFalse(desk.usedOfflineModel)
        XCTAssertTrue(desk.output.lowercased().contains("tomorrow"))
        desk.start(on: .page)
        XCTAssertFalse(desk.needsPermission)
        desk.cancel()
    }
}
