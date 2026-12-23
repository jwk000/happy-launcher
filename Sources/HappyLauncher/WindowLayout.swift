import AppKit
import ApplicationServices

enum Tile: String, CaseIterable {
    case left = "左半屏", right = "右半屏", top = "上半屏", bottom = "下半屏"
    case upperLeft = "左上", upperRight = "右上", lowerLeft = "左下", lowerRight = "右下"
    case one = "左 1/3", two = "右 2/3", center = "居中", full = "铺满", grid = "平铺所选"
    func frame(in bounds: CGRect, index: Int = 0, count: Int = 1) -> CGRect {
        var col = 0, row = 0, cols = 2, rows = 1, span = 1
        switch self {
        case .left: break
        case .right: col = 1
        case .top,.bottom: cols = 1; rows = 2; row = self == .bottom ? 1 : 0
        case .upperLeft,.upperRight,.lowerLeft,.lowerRight:
            rows = 2; col = [.upperRight,.lowerRight].contains(self) ? 1 : 0
            row = [.lowerLeft,.lowerRight].contains(self) ? 1 : 0
        case .one: cols = 3
        case .two: cols = 3; col = 1; span = 2
        case .full: return bounds
        case .center: return bounds.insetBy(dx:bounds.width*0.12,dy:bounds.height*0.1).integral
        case .grid:
            cols = max(1,Int(ceil(sqrt(Double(count)))))
            rows = max(1,(count+cols-1)/cols); col = index % cols; row = index / cols
        }
        let w = bounds.width/CGFloat(cols), h = bounds.height/CGFloat(rows)
        return CGRect(x:bounds.minX+w*CGFloat(col),y:bounds.minY+h*CGFloat(row),width:w*CGFloat(span),height:h)
            .insetBy(dx:3,dy:3).integral
    }
}
struct DeskScreen: Identifiable, Sendable {
    let id: String
    let name: String
    let bounds: CGRect
    static func flip(_ rect: CGRect, at height: CGFloat) -> CGRect {
        CGRect(x:rect.minX,y:height-rect.maxY,width:rect.width,height:rect.height)
    }
    @MainActor static var displays: [Self] {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return NSScreen.screens.map { screen in
            let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let uuid = CGDisplayCreateUUIDFromDisplayID(number).map { CFUUIDCreateString(nil,$0.takeRetainedValue()) as String } ?? String(number)
            return Self(id:uuid,name:screen.localizedName,bounds:flip(screen.visibleFrame,at:top))
        }
    }
}
struct DeskFrame: Codable, Equatable, Sendable {
    let display: String
    let relative: CGRect
    init?(_ rect: CGRect, screens: [DeskScreen]) {
        func area(_ screen: DeskScreen) -> CGFloat {
            let r = rect.intersection(screen.bounds)
            return r.isNull ? 0 : r.width*r.height
        }
        guard rect.width>0,rect.height>0, let screen = screens.max(by:{area($0)<area($1)}) else { return nil }
        let b = screen.bounds
        guard b.width>0,b.height>0 else { return nil }
        display = screen.id
        relative = CGRect(x:(rect.minX-b.minX)/b.width,y:(rect.minY-b.minY)/b.height,width:rect.width/b.width,height:rect.height/b.height)
    }
    func resolved(_ screens: [DeskScreen]) -> CGRect? {
        guard let b = (screens.first { $0.id == display } ?? screens.first)?.bounds else { return nil }
        let frame = CGRect(x:b.minX+relative.minX*b.width,y:b.minY+relative.minY*b.height,
                           width:relative.width*b.width,height:relative.height*b.height).integral
        return DesktopGeometry.fit(frame,to:b)
    }
}

struct WindowStamp: Identifiable, Codable, Sendable {
    var id: String
    var bundle: String
    var name: String
    var title: String
    var document: String?
    var frame: DeskFrame
    func match(_ windows: [LiveWindow]) -> LiveWindow? {
        let owned = windows.filter { $0.appBundleID == bundle && (!bundle.isEmpty || $0.appName == name) }
        if let exact = owned.first(where:{ $0.id == id && (document == nil || document == $0.document) }) { return exact }
        guard !bundle.isEmpty else { return nil }
        let matches = owned.filter { candidate in
            if let document, !document.isEmpty { return candidate.document == document }
            return title != "未命名窗口" && !title.isEmpty && candidate.title == title
        }
        return matches.count == 1 ? matches.first : nil
    }
}
enum WindowLayout {
    static func frame(_ window: AXUIElement) -> CGRect? {
        func value(_ key: String) -> AXValue? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window,key as CFString,&result) == .success,
                  let result, CFGetTypeID(result) == AXValueGetTypeID() else { return nil }
            return (result as! AXValue)
        }
        guard let pos = value(kAXPositionAttribute),let size = value(kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos,.cgPoint,&p),AXValueGetValue(size,.cgSize,&s),s.width>0,s.height>0 else { return nil }
        return CGRect(origin:p,size:s)
    }
    static func set(_ window: AXUIElement, frame target: CGRect) -> Bool {
        var full: CFTypeRef?
        if AXUIElementCopyAttributeValue(window,"AXFullScreen" as CFString,&full) == .success,full as? Bool == true { return false }
        var point = target.origin, size = target.size
        guard let p = AXValueCreate(.cgPoint,&point), let s = AXValueCreate(.cgSize,&size) else { return false }
        _ = AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,p)
        _ = AXUIElementSetAttributeValue(window,kAXSizeAttribute as CFString,s)
        _ = AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,p)
        guard let actual = frame(window) else { return false }
        return abs(actual.minX-target.minX)<4 && abs(actual.minY-target.minY)<4 &&
            abs(actual.width-target.width)<4 && abs(actual.height-target.height)<4
    }
}
