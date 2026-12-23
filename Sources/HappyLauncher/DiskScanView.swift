import SwiftUI

struct DiskScanView: View {
    let model: LauncherModel
    @ObservedObject var scan: DiskScanModel
    @State private var volumes: [URL] = []
    @State private var dropping = false
    @State private var showingIssues = false

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                ToolNavigation(model: model, family: .files)
                Spacer()
                if scan.report != nil {
                    Button("清空结果") { scan.clear() }.controlSize(.small)
                }
            }
            HStack(spacing: 10) {
                Menu("扫描磁盘", systemImage: "internaldrive") {
                    Button("启动磁盘  /") { scan.start(URL(fileURLWithPath: "/")) }
                    ForEach(volumes, id: \.self) { url in
                        Button(url.lastPathComponent) { scan.start(url) }
                    }
                    Divider()
                    Button("用户主目录") { scan.start(FileManager.default.homeDirectoryForCurrentUser) }
                    Button("下载") { scan.start(URL.downloadsDirectory) }
                }.fixedSize().disabled(scan.progress != nil)
                Button("选择文件夹…", systemImage: "folder") { choose() }.disabled(scan.progress != nil)
                if let target = scan.target {
                    Text(target.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(target.path)
                }
                Spacer(minLength: 4)
                if scan.progress != nil || scan.loading {
                    Button("停止", systemImage: "stop.fill") { scan.cancel() }
                } else if let target = scan.target {
                    Button("重新扫描", systemImage: "arrow.clockwise") { scan.start(target) }
                }
            }
            Divider()
            if !scan.message.isEmpty {
                Text(scan.message).foregroundStyle(.orange).lineLimit(2).textSelection(.enabled)
            }
            if let progress = scan.progress {
                scanning(progress)
            } else if let page = scan.page, let report = scan.report {
                results(page, report)
            } else {
                landing
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reloadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in reloadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in reloadVolumes() }
        .overlay {
            if dropping { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.launcherAccent, lineWidth: 3) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard urls.count == 1, let url = urls.first, url.isFileURL, scan.progress == nil else { return false }
            scan.start(url)
            return true
        } isTargeted: { dropping = $0 }
    }

    private func reloadVolumes() {
        volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes)?
            .filter { $0.path.hasPrefix("/Volumes/") } ?? []
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "扫描"
        if panel.runModal() == .OK, let url = panel.url { scan.start(url) }
    }

    private var landing: some View {
        VStack(spacing: 16) {
            Image(systemName: "chart.pie.fill").font(.system(size: 48)).foregroundStyle(Color.launcherAccent)
            Text("查看磁盘空间分布").font(.title2.bold())
            Text("拖入文件夹，或选择要扫描的位置。可在扇形图和矩形图之间切换。")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("扫描启动磁盘", systemImage: "internaldrive") { scan.start(URL(fileURLWithPath: "/")) }
                    .buttonStyle(LauncherActionStyle())
                Button("用户主目录", systemImage: "house") { scan.start(FileManager.default.homeDirectoryForCurrentUser) }
                Button("下载", systemImage: "arrow.down.circle") { scan.start(URL.downloadsDirectory) }
            }
            Text("只读取文件元数据，包含隐藏项和应用包。受保护目录可能需要系统授权。")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scanning(_ progress: DiskProgress) -> some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("正在扫描 · \(diskSize(progress.usage.bytes))").font(.title2.bold()).monospacedDigit()
            Text("\(progress.usage.folders) 个目录   ·   \(progress.usage.files) 个文件   ·   \(progress.skipped) 项未读取")
            Text(progress.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Text("切换到其他工具后会继续扫描").font(.caption).foregroundStyle(.secondary)
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func results(_ page: DiskPage, _ report: DiskReport) -> some View {
        let here = page.trail.last ?? report.root
        HStack(spacing: 8) {
            Button { scan.navigate(Array(page.trail.dropLast())) } label: { Image(systemName: "arrow.up") }
                .disabled(page.trail.count < 2).help("上一级")
            Menu {
                ForEach(page.trail.indices, id: \.self) { i in
                    Button(page.trail[i].name) { scan.navigate(Array(page.trail.prefix(i + 1))) }
                }
            } label: {
                Label(here.name, systemImage: "folder.fill").lineLimit(1)
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 210).help(here.path)
            Text(diskSize(page.total)).font(.title3.bold()).monospacedDigit().fixedSize()
            Text("\(here.usage.folders) 个目录 · \(here.usage.files) 个文件")
                .lineLimit(1).foregroundStyle(.secondary).font(.callout)
            Spacer(minLength: 0)
            Picker("空间分布", selection: $scan.radial) {
                Text("扇形图").tag(true)
                Text("矩形图").tag(false)
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        HStack(spacing: 14) {
            ZStack {
                if page.total > 0 {
                    DiskCharts(page: page, radial: scan.radial, selected: scan.largest ? nil : scan.selection,
                               select: { path in
                                   scan.largest = false
                                   scan.query = ""
                                   scan.selection = path
                               }, open: { route in
                                   if let last = route.last {
                                       if last.folder == nil { reveal(last) }
                                       else { scan.navigate(page.trail + route) }
                                   } else if page.trail.count > 1 { scan.navigate(Array(page.trail.dropLast())) }
                               }).id(here.path)
                } else {
                    ContentUnavailableView("没有占用磁盘块的文件", systemImage: "folder",
                                           description: Text("零占用项目仍可在右侧查看。"))
                }
                if scan.loading { ProgressView().padding(12).launcherCard() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).launcherCard()
            DiskList(model: model, scan: scan, page: page, report: report)
                .frame(minWidth: 310, idealWidth: 340, maxWidth: 390)
        }
        HStack(spacing: 10) {
            Text("单击选中，双击进入目录或在 Finder 中定位文件。").foregroundStyle(.secondary)
            Spacer()
            if let capacity = report.capacity {
                Text("所在卷可用 \(diskSize(capacity.free)) / \(diskSize(capacity.total))").foregroundStyle(.secondary)
            }
            let skipped = report.progress.skipped
            Button(skipped > 0 ? "未读取 \(skipped) 项" : "统计说明",
                   systemImage: skipped > 0 ? "exclamationmark.triangle" : "info.circle") {
                showingIssues.toggle()
            }.controlSize(.small).foregroundStyle(skipped > 0 ? .orange : Color.launcherAccent)
            .popover(isPresented: $showingIssues) { details(report) }
        }.font(.caption)
    }

    private func details(_ report: DiskReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("扫描范围与占用").font(.headline)
            Text("按普通文件的已分配磁盘块统计，不跨卷。APFS 克隆、快照、系统保留和未授权目录等会造成与系统用量的差异。")
            Text("已忽略 \(report.progress.links) 个符号链接。\(report.progress.repeated) 个重复硬链接仅在首次遇到的路径计入大小。")
            Text("图中小项会合并，进入目录时重新读取本层文件。大文件列表取整个扫描范围内占用最大的 100 个非零文件。")
            if !report.issues.isEmpty {
                Text("未读取 \(report.progress.skipped) 项 · 最多列出 20 项").fontWeight(.semibold)
                ScrollView { Text(report.issues.joined(separator: "\n")).font(.caption).textSelection(.enabled) }
                    .frame(maxHeight: 180)
            }
        }.padding(18).frame(width: 390).launcherPresentation()
    }
}

private func reveal(_ item: DiskEntry) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
}

private struct DiskList: View {
    let model: LauncherModel
    @ObservedObject var scan: DiskScanModel
    let page: DiskPage
    let report: DiskReport

    var body: some View {
        let rows = scan.largest ? report.largest : page.rows
        let total = scan.largest ? report.root.usage.bytes : page.total
        let selected = scan.selection.flatMap { path in rows.first { $0.path == path } }
        let visible = scan.query.isEmpty ? rows : rows.filter {
            (scan.largest ? $0.path : $0.name).localizedStandardContains(scan.query)
        }
        let ranks = Dictionary(uniqueKeysWithValues: page.parts.compactMap { part in
            part.route.first.map { ($0.path, part.rank) }
        })
        VStack(alignment: .leading, spacing: 9) {
            Picker("明细", selection: Binding(get: { scan.largest }, set: {
                scan.largest = $0
                scan.selection = nil
                scan.query = ""
            })) {
                Text("当前目录").tag(false)
                Text("全局大文件").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            ListFilter(scan.largest ? "筛选文件名或路径" : "筛选本层名称", text: $scan.query, voice: false)
                .onChange(of: scan.query) { _, value in
                    if !value.isEmpty { scan.selection = nil }
                }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(visible) { entry in
                            row(entry, ranks[entry.path], total)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(scan.selection == entry.path ? Color.launcherAccent.opacity(0.18) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if NSApp.currentEvent?.clickCount == 2 {
                                        if entry.folder != nil { scan.navigate(page.trail + [entry]) } else { reveal(entry) }
                                    } else { scan.selection = entry.path }
                                }
                                .contextMenu {
                                    if entry.folder != nil { Button("进入目录") { scan.navigate(page.trail + [entry]) } }
                                    Button("在 Finder 中显示") { reveal(entry) }
                                    Button("复制路径") { model.copy(entry.path) }
                                }
                        }
                    }
                }
                .onChange(of: scan.selection) { _, path in
                    if let path { Task { @MainActor in proxy.scrollTo(path) } }
                }
                .onChange(of: visible.first?.path) { _, path in
                    if let path, scan.selection == nil { Task { @MainActor in proxy.scrollTo(path, anchor: .top) } }
                }
                .overlay {
                    if visible.isEmpty { Text(rows.isEmpty ? "暂无项目" : "没有匹配的项目").foregroundStyle(.secondary) }
                }
            }
            Divider()
            let entry = selected ?? (scan.largest ? report.root : page.trail.last ?? report.root)
            Text(entry.path).font(.caption).lineLimit(1).truncationMode(.middle).help(entry.path).textSelection(.enabled)
            Text(entry.duplicate ? "硬链接 · 已在其他路径计入" : "占用 \(diskSize(entry.usage.bytes))  ·  逻辑大小 \(diskSize(entry.usage.logical))")
                .foregroundStyle(.secondary).font(.caption)
            HStack {
                Button("Finder 定位") { reveal(entry) }
                Button("复制路径") { model.copy(entry.path) }
                Spacer()
                if selected?.folder != nil {
                    Button("进入目录") { scan.navigate(page.trail + [entry]) }
                }
            }.controlSize(.small)
        }.padding(12).launcherCard()
    }

    private func row(_ entry: DiskEntry, _ rank: Int?, _ total: Int64) -> some View {
        HStack(spacing: 7) {
            if !scan.largest {
                Circle().fill(rank.map { DiskTile.color($0) } ?? .gray)
                    .frame(width: 8, height: 8)
            }
            Image(systemName: entry.folder != nil ? "folder.fill" : entry.duplicate ? "link" : "doc")
                .foregroundStyle(.secondary).frame(width: 16)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
            Text(diskSize(entry.usage.bytes)).monospacedDigit().fixedSize()
            Text(diskShare(entry.usage.bytes, total)).font(.caption).monospacedDigit()
                .foregroundStyle(.secondary).frame(width: 47, alignment: .trailing)
        }
        .padding(.vertical, 4).contentShape(Rectangle()).help(entry.path)
        .accessibilityElement(children: .combine)
    }
}
