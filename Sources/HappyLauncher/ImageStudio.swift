import SwiftUI
import UniformTypeIdentifiers

enum ShotMode: String, CaseIterable {
    case region = "区域截图", window = "窗口截图", screen = "主屏截图"
    var flags: [String] {
        switch self {
        case .region: ["-i"]
        case .window: ["-i", "-W"]
        case .screen: ["-m"]
        }
    }
}

enum Screenshot {
    static func take(_ mode: ShotMode, windowID: Int? = nil, rect: CGRect? = nil) async throws -> ToolImage? {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw WorkspaceError.message("请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许 HappyLauncher，然后重新启动。")
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("HappyShot-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        let url = dir.appendingPathComponent("截图 \(stamp.string(from: Date())).png")
        let flags: [String]
        if let rect { flags = ["-R\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"] }
        else { flags = windowID.map { ["-l\($0)"] } ?? mode.flags }
        let shadowFlags = rect == nil && mode != .screen ? ["-o"] : []
        let result = try await ProcessRunner.run(executable: "/usr/sbin/screencapture",
                                                 arguments: ["-x", "-t", "png"] + shadowFlags + flags + [url.path])
        guard fm.fileExists(atPath: url.path) else {
            if !CGPreflightScreenCaptureAccess() {
                throw WorkspaceError.message("未能截图。请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许 HappyLauncher。")
            }
            if mode != .screen && windowID == nil && rect == nil && result.output.isEmpty { return nil }
            throw WorkspaceError.message("未能截图。\(result.output)")
        }
        return try ToolImage.load(url)
    }
}

@MainActor
final class ImageStudio: ObservableObject {
    unowned let model: LauncherModel
    lazy var scrolling = ScrollingCapture(self)
    @Published private(set) var history: [ToolImage] = []
    @Published private(set) var current: ToolImage?
    @Published var message = ""
    @Published private(set) var capturing = false
    @Published var transcript = ""
    @Published private(set) var reading = false
    @Published var left: ToolImage? { didSet { loading[true] = nil; resetDiff() } }
    @Published var right: ToolImage? { didSet { loading[false] = nil; resetDiff() } }
    @Published private(set) var diff: PixelDiff?
    @Published private(set) var comparing = false
    @Published var tolerance = 0.0 { didSet { resetDiff() } }
    @Published var diffMessage = ""
    @Published var tool = ToolImage.Mark.none
    @Published var overlap = 0
    @Published var comparisonMode = PictureMode.wipe
    @Published var ratio = 0.5
    @Published var zoom = 1.0
    private var recognition: Task<String, Error>?
    private var comparison: Task<PixelDiff, Error>?
    private var request = UUID()
    private var diffID = UUID()
    private var loading: [Bool?: UUID] = [:]
    init(_ model: LauncherModel) { self.model = model }

    func select(_ image: ToolImage, add: Bool = true) {
        recognition?.cancel()
        reading = false
        request = UUID()
        transcript = ""
        message = ""
        loading[nil] = nil
        current = image
        if add {
            history.removeAll { $0.id == image.id }
            history.insert(image, at: 0)
            while history.count > 12 || history.reduce(0, { $0 + $1.width * $1.height }) > 64_000_000 {
                history.removeLast()
            }
        }
    }
    func clear() {
        request = UUID(); loading[nil] = nil
        recognition?.cancel()
        reading = false; current = nil; history.removeAll(); transcript = ""; message = ""
    }

    func capture(_ mode: ShotMode = .region, forOCR: Bool = false, side: Bool? = nil, toHandoff: Bool = false) {
        if scrolling.active { scrolling.take(); return }
        guard !capturing, model.commands.pendingCommand == nil, model.pinRequest == nil,
              !model.confirmingMerge, model.devices.composerDeviceID == nil, NSApp.modalWindow == nil else { return }
        _ = startCapture(mode,forOCR:forOCR,side:side,toHandoff:toHandoff)
    }

    func startCapture(_ mode: ShotMode, forOCR: Bool = false, side: Bool? = nil, toHandoff: Bool = false, forAssistant: Bool = false) -> Task<ToolImage?,Never>? {
        guard !scrolling.active,!capturing,model.commands.pendingCommand == nil,model.pinRequest == nil,
              !model.confirmingMerge,model.devices.composerDeviceID == nil,NSApp.modalWindow == nil else { return nil }
        capturing = true
        model.desktop.collapse()
        model.closeSearch?(true)
        let restore = model.prepareScreenshot?()
        return Task {
            let result: Result<ToolImage?, Error>
            do {
                try await Task.sleep(for: .milliseconds(230))
                result = .success(try await Screenshot.take(mode))
            } catch { result = .failure(error) }
            restore?()
            capturing = false
            switch result {
            case .success(let image?):
                if let side { assign(image, leftSide: side); model.manage(.imageCompare) }
                else {
                    select(image)
                    if forAssistant { return image }
                    if toHandoff { model.handoff.receive([.init(.image(image),"截图")]) }
                    else if forOCR { read(image) } else { pin(image) }
                }
                return image
            case .success(nil): message = "已取消截图"
            case .failure(let error): message = error.localizedDescription; model.manage(.shots)
            }
            return nil
        }
    }

    func choose(compare: Bool? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = compare != nil
        guard panel.runModal() == .OK else { return }
        load(panel.urls, side: compare)
    }

    func load(_ urls: [URL], side: Bool? = nil, autoOCR: Bool = false, autoPin: Bool = false) {
        let token = UUID()
        guard let url = urls.first else { return }
        let input = side != nil ? Array(urls.prefix(2)) : [url]
        let targets: [Bool?] = input.count == 2 ? [true, false] : [side]
        for target in targets { loading[target] = token }
        Task {
            do {
                let images = try await Task.detached(priority: .userInitiated) {
                    try input.map { try ToolImage.load($0) }
                }.value
                if side != nil {
                    for (target, image) in zip(targets, images) {
                        if let target, loading[target] == token { assign(image, leftSide: target) }
                    }
                } else {
                    guard loading[nil] == token else { return }
                    select(images[0])
                    if autoOCR { read(images[0]) } else if autoPin { pin(images[0]) }
                }
            } catch {
                guard targets.contains(where: { loading[$0] == token }) else { return }
                if autoPin { model.manage(.shots) }
                if side != nil { diffMessage = error.localizedDescription }
                else { message = error.localizedDescription }
            }
        }
    }

    func paste(side: Bool? = nil) {
        let clipboard = NSPasteboard.general
        if let data = clipboard.data(forType: .png) ?? clipboard.data(forType: .tiff) {
            ingest(data, side: side)
        } else if let urls = clipboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            load(urls, side: side)
        } else if side != nil { diffMessage = "剪贴板里没有图片。" }
        else { message = "剪贴板里没有图片。" }
    }
    func ingest(_ data: Data, side: Bool? = nil) {
        do {
            let image = try ToolImage.load(data, name: "剪贴板图片")
            if let side { assign(image, leftSide: side) } else { select(image) }
        } catch {
            if side != nil { diffMessage = error.localizedDescription }
            else { message = error.localizedDescription }
        }
    }
    func assign(_ image: ToolImage, leftSide: Bool) {
        if leftSide { left = image } else { right = image }
    }
    private func resetDiff() {
        diffID = UUID(); comparison?.cancel(); diff = nil; comparing = false; diffMessage = ""
    }
    func compare() {
        guard let left, let right else { return }
        resetDiff()
        let token = diffID, threshold = Int(tolerance)
        comparing = true
        let job = Task.detached(priority: .userInitiated) { try PixelDiff.compare(left, right, tolerance: threshold) }
        comparison = job
        Task {
            let result = await job.result
            guard token == diffID else { return }
            comparing = false
            switch result {
            case .success(let value): diff = value
            case .failure(let error): diffMessage = error.localizedDescription
            }
        }
    }
    func read(_ image: ToolImage) {
        if current?.id != image.id { select(image) }
        model.manage(.shots)
        recognition?.cancel()
        let token = UUID()
        request = token
        reading = true
        message = "正在本机识别文字…"
        let job = Task.detached(priority: .userInitiated) { try image.recognize() }
        recognition = job
        Task {
            let result = await job.result
            guard request == token else { return }
            reading = false
            switch result {
            case .success(let text):
                transcript = text
                message = text.isEmpty ? "没有识别到文字，可尝试裁剪或使用更清晰的原图。" : "本机识别完成 · \(text.count) 字符"
            case .failure(let error): message = error.localizedDescription
            }
        }
    }
    func copy(_ image: ToolImage) {
        do {
            let data = try image.encoded()
            let item = NSPasteboardItem()
            item.setData(data, forType: .png)
            item.setString("1", forType: WorkspaceStore.ownCopyType)
            NSPasteboard.general.clearContents()
            message = NSPasteboard.general.writeObjects([item]) ? "已复制 PNG" : "复制失败"
        } catch { message = error.localizedDescription }
    }
    func save(_ image: ToolImage, jpeg: Bool = false, longest: Int = 0, quality: Double = 0.88) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = jpeg ? [.jpeg] : [.png]
        let suffix = longest > 0 ? "-缩放" : ""
        panel.nameFieldStringValue = (image.name as NSString).deletingPathExtension + suffix + (jpeg ? ".jpg" : ".png")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try image.encoded(jpeg: jpeg, quality: quality, longest: longest).write(to: url, options: .atomic); message = "已保存 · \(url.lastPathComponent)" }
        catch { NSAlert(error: error).runModal() }
    }
    func pin(_ image: ToolImage) {
        let desktop = model.desktop, key = FloatingID.picture(image.id)
        desktop.collapse()
        model.leaveStartForDesktop?()
        let panel = desktop.panel(key) { PicturePin(studio: self, image: image) }
        if !panel.isVisible {
            let ratio = min(1, min(640/image.size.width, 480/image.size.height))
            desktop.place(panel, size: NSSize(width: max(258, image.size.width * ratio + 12),
                                                height: max(140, image.size.height * ratio + 46)))
        }
        panel.ignoresMouseEvents = false
        desktop.present(panel)
    }
}

struct PicturePin: View {
    let studio: ImageStudio
    let image: ToolImage
    @State private var pinned = true
    @State private var copied = false
    private var desktop: FloatingWindows { studio.model.desktop }
    private var key: FloatingID { .picture(image.id) }
    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal")
                    Text(image.dimensions).font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }.overlay(MusicDragArea())
                Button { studio.copy(image); copied = studio.message == "已复制 PNG" } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }.help("复制图片")
                Button { studio.read(image) } label: { Image(systemName: "text.viewfinder") }.help("本机文字识别")
                Button { studio.save(image) } label: { Image(systemName: "square.and.arrow.down") }.help("保存 PNG")
                Menu {
                    Button("加入接力盘") { studio.model.handoff.receive([.init(.image(image),"桌面贴图")]) }
                    Button("标注与裁剪") { studio.select(image); studio.model.manage(.shots) }
                    Button("作为左图 A") { studio.left = image; studio.model.manage(.imageCompare) }
                    Button("作为右图 B") { studio.right = image; studio.model.manage(.imageCompare) }
                    Divider()
                    Button(pinned ? "取消置顶" : "窗口置顶") {
                        pinned.toggle(); desktop.panels[key]?.level = pinned ? .floating : .normal
                    }
                    Menu("不透明度") {
                        ForEach([35,55,75,90,100], id: \.self) { value in
                            Button("\(value)%") { desktop.panels[key]?.alphaValue = CGFloat(value)/100 }
                        }
                    }
                    Button("点击穿透（从菜单栏解除）") { desktop.panels[key]?.ignoresMouseEvents = true }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Button { desktop.close(key) } label: { Image(systemName: "xmark.circle.fill") }.help("收起贴图")
            }.padding(.horizontal, 6).frame(height: 28).buttonStyle(.plain)
            Image(decorative: image.cg, scale: 1).resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(MusicDragArea().help("拖动图片移动，拉伸边缘缩放"))
        }
        .padding(6).launcherPanel(radius: 13)
    }
}
