import Foundation
import Combine

struct DiskPage: Sendable {
    let trail: [DiskEntry]
    let rows: [DiskEntry]
    let parts: [DiskPart]
    let changed: Bool
    let total: Int64

    init(report: DiskReport, trail: [DiskEntry]) throws {
        self.trail = trail
        let current = trail.last ?? report.root
        (rows, changed) = try report.contents(of: current)
        total = rows.reduce(0) { $0 + $1.usage.bytes }
        parts = DiskPart.make(rows, total: total)
    }
}

// Both charts share the same cutoffs, colors and navigation targets. Group
// small entries without losing their bytes or removing them from the list.
struct DiskPart: Sendable {
    let title: String
    let bytes: Int64
    let rank: Int
    let route: [DiskEntry]
    var children: [DiskPart] = []
    var grouped = false

    static func make(_ rows: [DiskEntry], total: Int64) -> [Self] {
        guard total > 0 else { return [] }
        let minimum = max(1, total / 600)
        func split(_ entries: [DiskEntry], bytes: Int64, route: [DiskEntry], direct: Int64 = 0) -> [Self] {
            var result: [Self] = []
            var remaining = bytes - direct
            for (i, row) in entries.prefix(60).enumerated() {
                guard row.usage.bytes >= minimum else { break }
                remaining -= row.usage.bytes
                let next = route + [row]
                var part = Self(title: row.name, bytes: row.usage.bytes, rank: i, route: next)
                if let folder = row.folder, next.count < 5 {
                    let children = folder.children.prefix(60).prefix { $0.usage.bytes >= minimum }.map { child in
                        DiskEntry(path: DiskScanner.join(row.path, child.name), name: child.name,
                                  usage: child.usage, folder: child)
                    }
                    part.children = split(children, bytes: part.bytes, route: next, direct: folder.directBytes)
                }
                result.append(part)
            }
            if direct > 0 {
                result.append(Self(title: "直属文件", bytes: direct, rank: result.count, route: route, grouped: true))
            }
            if remaining > 0 {
                result.append(Self(title: "其他小项", bytes: remaining, rank: result.count, route: route, grouped: true))
            }
            return result.sorted { $0.bytes > $1.bytes }
        }
        return split(rows, bytes: total, route: [])
    }
}

@MainActor
final class DiskScanModel: ObservableObject {
    @Published private(set) var target: URL?
    @Published private(set) var progress: DiskProgress?
    @Published private(set) var report: DiskReport?
    @Published private(set) var page: DiskPage?
    @Published private(set) var loading = false
    @Published private(set) var message = ""
    @Published var selection: String?
    @Published var query = ""
    @Published var largest = false
    @Published var radial = true

    private var job: Task<Void, Never>?
    private var generation = UUID()

    func clear() {
        cancel()
        report = nil
        page = nil
        target = nil
        message = ""
        resetSelection()
    }

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        progress = nil
        loading = false
        message = "已停止扫描"
    }

    private func resetSelection() {
        selection = nil
        query = ""
        largest = false
    }

    func start(_ url: URL) {
        clear()
        target = url
        progress = DiskProgress(path: url.path)
        let id = generation
        let update: @Sendable (DiskProgress) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.generation == id, self.progress != nil else { return }
                self.progress = value
            }
        }
        job = Task.detached(priority: .utility) { [weak self] in
            do {
                let report = try DiskScanner.scan(url, update: update)
                let page = try DiskPage(report: report, trail: [report.root])
                await self?.finish(id, report: report, page: page)
            } catch {
                await self?.fail(id, error.localizedDescription)
            }
        }
    }

    func navigate(_ trail: [DiskEntry]) {
        guard let report, !trail.isEmpty else { return }
        job?.cancel()
        let id = UUID()
        generation = id
        loading = true
        message = ""
        job = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let next = try DiskPage(report: report, trail: trail)
                await self?.finish(id, report: report, page: next)
            } catch {
                await self?.fail(id, error.localizedDescription)
            }
        }
    }

    private func finish(_ id: UUID, report: DiskReport, page: DiskPage) {
        guard generation == id else { return }
        self.report = report
        self.page = page
        resetSelection()
        progress = nil
        loading = false
        job = nil
        message = page.changed ? "目录内容已变化或读取不完整，建议重新扫描。" : ""
    }

    private func fail(_ id: UUID, _ error: String) {
        guard generation == id else { return }
        progress = nil
        loading = false
        job = nil
        message = "无法读取，\(error)"
    }
}
