import Darwin
import SwiftUI
import XCTest
@testable import HappyLauncher

final class DiskScannerTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testNestedHiddenPackageHardLinksSparseFileAndCycle() throws {
        let root = try directory()
        let package = root.appendingPathComponent(".hidden/Example.app", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        let original = package.appendingPathComponent("中文 文档")
        try Data(repeating: 42, count: 7900).write(to: original)
        try fm.linkItem(at: original, to: root.appendingPathComponent("hard"))
        try fm.createSymbolicLink(at: package.appendingPathComponent("cycle"), withDestinationURL: root)
        let sparse = root.appendingPathComponent("sparse")
        try Data([1]).write(to: sparse)
        let file = try FileHandle(forWritingTo: sparse)
        try file.truncate(atOffset: 1 << 26)
        try file.close()
        var a = stat(), b = stat()
        XCTAssertEqual(lstat(original.path, &a), 0)
        XCTAssertEqual(lstat(sparse.path, &b), 0)
        let report = try DiskScanner.scan(root)
        XCTAssertEqual(report.root.usage, DiskUsage(bytes: (a.st_blocks + b.st_blocks) * 512,
                                                   logical: a.st_size + b.st_size, files: 3, folders: 2))
        XCTAssertEqual(report.progress.usage, report.root.usage)
        XCTAssertEqual(report.progress.links, 1)
        XCTAssertEqual(report.progress.repeated, 1)
        XCTAssertEqual(report.progress.skipped, 0)
        XCTAssertEqual(report.largest.count, 2)
        let page = try DiskPage(report: report, trail: [report.root])
        XCTAssertFalse(page.changed)
        XCTAssertEqual(page.total, report.root.usage.bytes)
        let hidden = try XCTUnwrap(page.rows.first { $0.name == ".hidden" })
        let app = try XCTUnwrap(report.contents(of: hidden).rows.first)
        XCTAssertEqual(app.name, "Example.app")
        let content = try XCTUnwrap(report.contents(of: app).rows.first)
        XCTAssertEqual(content.name, original.lastPathComponent)
        XCTAssertNotEqual(content.duplicate, page.rows.first { $0.name == "hard" }?.duplicate)
        XCTAssertThrowsError(try DiskScanner.scan(original))
        XCTAssertThrowsError(try DiskScanner.scan(package.appendingPathComponent("cycle")))
    }

    func testLargeFileLimitOrderingAndChangedDirectory() throws {
        let root = try directory()
        for i in 1...105 {
            try Data(repeating: 3, count: i * 4096).write(to: root.appendingPathComponent("file-\(i)"))
        }
        let report = try DiskScanner.scan(root)
        let page = try DiskPage(report: report, trail: [report.root])
        XCTAssertFalse(page.changed)
        XCTAssertEqual(page.rows.count, 105)
        XCTAssertEqual(report.largest.count, 100)
        XCTAssertEqual(report.largest.map(\.usage.bytes), page.rows.prefix(100).map(\.usage.bytes))
        XCTAssertEqual(page.parts.reduce(Int64(0)) { $0 + $1.bytes }, page.total)
        XCTAssertTrue(page.parts.contains { $0.grouped })
        try Data([42]).write(to: root.appendingPathComponent("new"))
        XCTAssertTrue(try report.contents(of: report.root).changed)
    }

    func testEmptyDirectoryAndUnreadableChild() throws {
        let root = try directory()
        let report = try DiskScanner.scan(root)
        let page = try DiskPage(report: report, trail: [report.root])
        XCTAssertEqual(page.total, 0)
        XCTAssertTrue(page.parts.isEmpty)
        XCTAssertTrue(page.rows.isEmpty)
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        guard getuid() != 0 else { return }
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o700) }
        let next = try DiskScanner.scan(root)
        XCTAssertEqual(next.progress.skipped, 1)
        XCTAssertTrue(next.issues.first?.contains("locked") == true)
    }

    func testChartAnglesAreaNavigationAndFullCircle() throws {
        let sub = DiskFolder(name: "sub", usage: DiskUsage(bytes: 2), directBytes: 2)
        let folder = DiskFolder(name: "folder", usage: DiskUsage(bytes: 3), children: [sub], directBytes: 1)
        let entry = DiskEntry(path: "/folder", name: "folder", usage: folder.usage, folder: folder)
        let file = DiskEntry(path: "/file", name: "file", usage: DiskUsage(bytes: 1))
        let parts = DiskPart.make([entry, file], total: 4)
        XCTAssertEqual(parts.first?.children.map(\.bytes), [2, 1])
        let frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        let rings = DiskTile.layout(parts, in: frame, radial: true)
        func route(_ x: Double, _ y: Double) -> [String]? {
            rings.first { $0.contains(CGPoint(x: x, y: y)) }?.part.route.map(\.name)
        }
        XCTAssertNil(route(200, 200))
        XCTAssertEqual(route(250, 250), ["folder"])
        XCTAssertEqual(route(150, 150), ["folder"])
        XCTAssertEqual(route(250, 150), ["file"])
        XCTAssertEqual(route(200, 320), ["folder", "sub"])
        let boxes = DiskTile.layout(parts, in: frame, radial: false).filter { $0.depth == 0 }
        XCTAssertEqual(boxes.map { $0.shape.boundingRect.width }, [298, 98])
        let full = DiskTile.layout(DiskPart.make([file], total: 1), in: frame, radial: true)
        XCTAssertTrue(try XCTUnwrap(full.first).shape.contains(CGPoint(x: 200, y: 265)))
    }

    @MainActor func testCancelReplacementAndNavigation() async throws {
        let root = try directory()
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data([1]).write(to: sub.appendingPathComponent("file"))
        let scan = DiskScanModel()
        scan.start(sub)
        scan.cancel()
        scan.start(root)
        for _ in 0..<200 where scan.progress != nil { try await Task.sleep(for: .milliseconds(10)) }
        let page = try XCTUnwrap(scan.page)
        XCTAssertEqual(page.trail.first?.path, root.path)
        let folder = try XCTUnwrap(page.rows.first)
        scan.radial = false
        scan.navigate(page.trail + [folder])
        for _ in 0..<200 where scan.loading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(scan.page?.rows.first?.name, "file")
        XCTAssertFalse(scan.radial)
        scan.start(root)
        scan.clear()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(scan.report)
        XCTAssertNil(scan.page)
        XCTAssertNil(scan.progress)
    }
}
