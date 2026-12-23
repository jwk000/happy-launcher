import SwiftUI

extension ToolImage {
    /// Compare the bottom of the accumulated image with the next viewport. Ignore scrollbars
    /// and require horizontal detail on several rows so solid backgrounds cannot align by chance.
    func matchingOverlap(_ next: ToolImage) throws -> Int? {
        guard width == next.width, next.height <= height, width >= 32, next.height >= 50 else { return nil }
        let h = next.height, w = width
        let bottom = try Self.bitmap(w,h), view = try Self.bitmap(w,h)
        bottom.draw(cg, in: CGRect(origin: .zero,size:size))
        view.draw(next.cg, in: CGRect(origin:.zero,size:next.size))
        defer { withExtendedLifetime((bottom,view)) {} }
        let a = bottom.data!.assumingMemoryBound(to: UInt8.self), b = view.data!.assumingMemoryBound(to: UInt8.self)
        let samples = Array(stride(from: w/20, to: w-w/20, by: max(1,w/64)))
        func aligned(_ overlap: Int) -> Bool {
            var detail = 0
            for y in stride(from: 0, to: overlap, by: max(1,overlap/64)) {
                var varied = false, misses = 0
                let ai = (h-overlap+y)*w*4, bi = y*w*4
                for x in samples {
                    for channel in 0..<3 {
                        let i = x*4+channel
                        if abs(Int(a[ai+i])-Int(b[bi+i])) > 7 { misses += 1 }
                        if abs(Int(b[bi+i])-Int(b[bi+samples[0]*4+channel])) > 18 { varied = true }
                    }
                    if misses > 4 { return false }
                }
                if varied { detail += 1 }
            }
            return detail >= 3
        }
        if aligned(h) { return nil }
        var match: Int?
        for count in stride(from:h-1,through:max(24,h/10),by:-1) {
            if aligned(count) {
                if match != nil { return nil }
                match = count
            }
        }
        return match
    }
}

private final class CaptureSelection: NSView {
    var finish: ((NSRect) -> Void)?
    private var origin = NSPoint.zero
    private var selection = NSRect.zero
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { origin = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
        let end = event.locationInWindow
        selection = NSRect(x: min(origin.x,end.x),y:min(origin.y,end.y),
                           width:abs(origin.x-end.x),height:abs(origin.y-end.y)).integral.intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        if selection.width >= 50, selection.height >= 60 { finish?(selection) }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.34).setFill()
        bounds.fill()
        if !selection.isEmpty {
            NSColor.clear.setFill()
            selection.fill(using: .copy)
            NSColor.systemMint.setStroke()
            let border = NSBezierPath(rect:selection); border.lineWidth = 2; border.stroke()
        }
        let text = "框选滚动内容，避开固定栏  ·  至少 50 × 60  ·  Esc 取消"
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:16,weight:.semibold),
                                                   .foregroundColor:NSColor.white]
        let size = (text as NSString).size(withAttributes:attrs)
        let p = NSPoint(x:bounds.midX-size.width/2, y:bounds.maxY-68)
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect:NSRect(origin:p,size:size).insetBy(dx:-16,dy:-10),xRadius:12,yRadius:12).fill()
        (text as NSString).draw(at:p,withAttributes:attrs)
    }
}

/// Each segment is explicitly requested by the user. Nothing observes or drives scrolling.
@MainActor
final class ScrollingCapture: ObservableObject {
    private unowned let studio: ImageStudio
    private var selectionWindow: StartWindow?
    private var restore: (() -> Void)?
    private var area: CGRect?
    private var previous: NSRunningApplication?
    private var image: ToolImage?
    private var pending: ToolImage?
    @Published private(set) var active = false
    @Published private(set) var taking = false
    @Published private(set) var count = 0
    @Published private(set) var status = ""
    init(_ studio: ImageStudio) { self.studio = studio }

    func begin() {
        guard !active, !studio.capturing, let screen = studio.model.desktop.pointerScreen else { return }
        let model = studio.model
        model.desktop.collapse(); model.closeSearch?(true)
        previous = NSWorkspace.shared.frontmostApplication
        restore = model.prepareScreenshot?()
        active = true
        let window = StartWindow(contentRect:screen.frame,styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear; window.isOpaque = false; window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.onEscape = { [weak self] in self?.end(save:false) }
        let surface = CaptureSelection(frame:NSRect(origin:.zero,size:screen.frame.size))
        surface.finish = { [weak self,weak window] rect in
            guard let self, let window else { return }
            let selection = window.convertToScreen(rect)
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            area = CGRect(x:selection.minX,y:top-selection.maxY,width:selection.width,height:selection.height)
            window.orderOut(nil)
            selectionWindow = nil
            previous?.activate(options:[])
            take()
        }
        window.contentView = surface
        selectionWindow = window
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
    }
    func take() {
        guard active, !taking, let area else { return }
        let desktop = studio.model.desktop
        desktop.panels[.scrollShot]?.orderOut(nil)
        pending = nil
        taking = true
        Task {
            do {
                try await Task.sleep(for:.milliseconds(200))
                guard let shot = try await Screenshot.take(.region,rect:area) else { throw WorkspaceError.message("无法截取此区域。") }
                if let image {
                    let merged = try await Task.detached(priority:.userInitiated) { () -> ToolImage? in
                        guard let overlap = try image.matchingOverlap(shot) else { return nil }
                        return try image.appending(shot, overlap:overlap)
                    }.value
                    if let merged { self.image = merged; count += 1 }
                    else { pending = shot }
                } else { image = shot; count = 1 }
                status = pending == nil ? "已拼 \(count) 段 · 向下滚动，保留约 1/3 重叠" : "重叠不明确，请调整滚动位置后重试"
            } catch {
                status = error.localizedDescription
                if image == nil {
                    taking = false; end(save:false); studio.message = status; studio.model.manage(.shots); return
                }
            }
            taking = false
            let panel = desktop.panel(.scrollShot) { ScrollControls(session:self) }
            if count == 1 && pending == nil { desktop.place(panel,size:NSSize(width:345,height:94)) }
            desktop.present(panel)
        }
    }
    var canAdjust: Bool { pending != nil }
    func end(save: Bool, manual: Bool = false) {
        guard !taking else { return }
        selectionWindow?.orderOut(nil); selectionWindow = nil
        studio.model.desktop.close(.scrollShot)
        restore?(); restore = nil
        active = false; area = nil
        if manual, let image, let pending {
            studio.left = image; studio.right = pending; studio.model.manage(.imageCompare)
            studio.diffMessage = "切换到「长图拼接」，填写两段重叠的像素行数。"
        } else if save, let image {
            studio.select(image)
            studio.pin(image)
        } else { previous?.activate(options:[]) }
        image = nil; pending = nil; count = 0; previous = nil
    }
}

private struct ScrollControls: View {
    @ObservedObject var session: ScrollingCapture
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Label(session.status,systemImage:"line.3.horizontal").font(.callout).lineLimit(2)
                .frame(maxWidth:.infinity,alignment:.leading).overlay(MusicDragArea())
            HStack {
                Button("截下一段") { session.take() }.buttonStyle(LauncherActionStyle())
                if session.canAdjust { Button("手动拼接") { session.end(save:false,manual:true) } }
                Spacer()
                Button("完成") { session.end(save:true) }
                Button("取消") { session.end(save:false) }
            }.controlSize(.small)
        }.padding(12).launcherPanel(radius: 14)
    }
}
