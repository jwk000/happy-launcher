import XCTest
@testable import HappyLauncher

final class LaunchVersionTests: XCTestCase {
    func testReleaseThenBuildAreComparedNumerically() throws {
        let versions = try [("2.9.1", "9"), ("2.9.1", "10"), ("2.9.1", "10.1"),
                            ("2.9.2", "1"), ("2.10", "1"), ("3", "1")].map {
            try XCTUnwrap(LaunchVersion(version: $0.0, build: $0.1))
        }
        for (earlier, later) in zip(versions, versions.dropFirst()) { XCTAssertLessThan(earlier, later) }
        XCTAssertEqual(LaunchVersion(version: "2.10.0", build: "1.0"), versions[4])
        XCTAssertNil(LaunchVersion(version: "2..1", build: "2"))
        XCTAssertNil(LaunchVersion(version: "2.9.1", build: "unknown"))
        XCTAssertNil(LaunchVersion(version: "3-beta", build: "2"))
    }

    @MainActor func testLaunchAlertDistinguishesSameAndOlderBuilds() throws {
        let current = try XCTUnwrap(LaunchVersion(version: "2.9.1", build: "25"))
        let old = try XCTUnwrap(LaunchVersion(version: "2.9.1", build: "24"))
        let sameMessage = SingleInstance.duplicateMessage(running: current, attempted: current)
        let oldMessage = SingleInstance.duplicateMessage(running: current, attempted: old)
        XCTAssertTrue(sameMessage.contains("相同版本"))
        XCTAssertTrue(oldMessage.contains("更高版本"))
        XCTAssertTrue(oldMessage.contains(current.description))
        XCTAssertTrue(oldMessage.contains(old.description))
    }
}
