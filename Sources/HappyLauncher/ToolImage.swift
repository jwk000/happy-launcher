import AppKit
import ImageIO
import UniformTypeIdentifiers
import Vision

struct ToolImage: Identifiable, Sendable {
    let id = UUID()
    let cg: CGImage
    let name: String
    var width: Int { cg.width }
    var height: Int { cg.height }
    var size: CGSize { CGSize(width: width, height: height) }
    var dimensions: String { "\(width) × \(height)" }
    static let maxPixels = 32_000_000

    static func check(_ width: Int, _ height: Int) throws {
        guard width > 0, height > 0, width <= maxPixels / height else {
            throw WorkspaceError.message("图片尺寸无效或超过 3200 万像素，请缩小图片再试。")
        }
    }
    static func load(_ url: URL) throws -> Self {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw WorkspaceError.message("无法读取 \(url.lastPathComponent)") }
        return try decode(source, name: url.lastPathComponent)
    }
    static func load(_ bytes: Data, name: String) throws -> Self {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { throw WorkspaceError.message("没有可用的图片数据。") }
        return try decode(source, name: name)
    }
    private static func decode(_ source: CGImageSource, name: String) throws -> Self {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int else {
            throw WorkspaceError.message("无法读取图片尺寸。")
        }
        try check(width, height)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                                       kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw WorkspaceError.message("图片解码失败。")
        }
        return Self(cg: cg, name: name)
    }
    static func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
        try check(w,h)
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw WorkspaceError.message("无法分配图片缓冲区。") }
        context.clear(CGRect(x: 0, y: 0, width: w, height: h))
        return context
    }
    static func finish(_ context: CGContext, name: String) throws -> ToolImage {
        guard let cg = context.makeImage() else { throw WorkspaceError.message("生成图片失败。") }
        return ToolImage(cg: cg, name: name)
    }
    func encoded(jpeg: Bool = false, quality: Double = 0.88, longest: Int = 0) throws -> Data {
        var raster = cg
        if jpeg || longest > 0 && longest < max(width,height) {
            let factor = longest > 0 ? min(1, Double(longest) / Double(max(width,height))) : 1
            let w = max(1, Int((Double(width) * factor).rounded())), h = max(1, Int((Double(height) * factor).rounded()))
            let ctx = try Self.bitmap(w,h)
            let bounds = CGRect(x: 0, y: 0, width: w, height: h)
            if jpeg { ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(bounds) }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: bounds)
            raster = try Self.finish(ctx, name: name).cg
        }
        let bytes = NSMutableData()
        let type: UTType = jpeg ? .jpeg : .png
        guard let dst = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else {
            throw WorkspaceError.message("无法创建图片输出。")
        }
        let options: [CFString: Any] = jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
        CGImageDestinationAddImage(dst, raster, options as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { throw WorkspaceError.message("图片编码失败。") }
        return bytes as Data
    }
    func recognize() throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
    enum Mark: String, CaseIterable {
        case none = "查看", crop = "裁剪", box = "红框", arrow = "箭头", cover = "遮挡", color = "取色"
    }
    func hex(x: Int, y: Int) throws -> String {
        let ctx = try Self.bitmap(1,1)
        ctx.draw(cg, in: CGRect(x: -x, y: y - height + 1, width: width, height: height))
        defer { withExtendedLifetime(ctx) {} }
        let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let a = max(1, Int(p[3]))
        return String(format: "#%02X%02X%02X", Int(p[0])*255/a, Int(p[1])*255/a, Int(p[2])*255/a)
    }
    // Editor coordinates are top-left pixel positions. Core Graphics drawing uses bottom-left.
    func marked(_ tool: Mark, from a: CGPoint, to b: CGPoint) throws -> ToolImage {
        let rect = CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
            .integral.intersection(CGRect(origin: .zero, size: size))
        guard hypot(b.x-a.x,b.y-a.y) > 2, tool == .arrow || !rect.isEmpty else { return self }
        if tool == .crop, let crop = cg.cropping(to: rect) {
            return ToolImage(cg: crop, name: "裁剪 · " + name)
        }
        let ctx = try Self.bitmap(width,height)
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        ctx.translateBy(x: 0, y: size.height); ctx.scaleBy(x: 1,y: -1)
        let weight = max(3, min(size.width,size.height) / 220)
        ctx.setLineWidth(weight)
        ctx.setStrokeColor(CGColor(red: 1, green: 0.19, blue: 0.13, alpha: 1))
        ctx.setLineCap(.round)
        switch tool {
        case .cover: ctx.setFillColor(CGColor(gray: 0.07, alpha: 1)); ctx.fill(rect)
        case .box: ctx.stroke(rect)
        case .arrow:
            ctx.move(to: a); ctx.addLine(to: b)
            let angle = atan2(b.y-a.y,b.x-a.x)
            for delta in [-0.50, 0.50] {
                ctx.move(to: b)
                ctx.addLine(to: CGPoint(x: b.x-weight*5*cos(angle+delta), y: b.y-weight*5*sin(angle+delta)))
            }
            ctx.strokePath()
        default: return self
        }
        return try Self.finish(ctx, name: name)
    }

    func appending(_ next: ToolImage, overlap: Int) throws -> ToolImage {
        guard width == next.width, overlap >= 0, overlap < min(height,next.height) else {
            throw WorkspaceError.message("长图需要两张等宽图片，重叠行数必须小于两图高度。")
        }
        let ctx = try Self.bitmap(width, height + next.height - overlap)
        ctx.draw(cg, in: CGRect(x: 0, y: next.height-overlap, width: width, height: height))
        guard let tail = next.cg.cropping(to: CGRect(x: 0, y: overlap, width: width, height: next.height-overlap))
        else { throw WorkspaceError.message("无法拼接这张图片。") }
        ctx.draw(tail, in: CGRect(x: 0, y: 0, width: width, height: next.height-overlap))
        return try Self.finish(ctx, name: "滚动长图")
    }
}

struct PixelDiff: Sendable {
    let image: ToolImage
    let changed: Int
    let compared: Int
    let bounds: CGRect?
    var summary: String {
        "\(changed) / \(compared) 像素不同 · " + String(format: "%.3f%%", 100 * Double(changed) / Double(compared))
    }

    static func compare(_ a: ToolImage, _ b: ToolImage, tolerance: Int) throws -> PixelDiff {
        let w = max(a.width,b.width), h = max(a.height,b.height)
        let lhs = try ToolImage.bitmap(w,h), rhs = try ToolImage.bitmap(w,h)
        lhs.draw(a.cg, in: CGRect(x: 0, y: h-a.height, width: a.width, height: a.height))
        rhs.draw(b.cg, in: CGRect(x: 0, y: h-b.height, width: b.width, height: b.height))
        defer { withExtendedLifetime(rhs) {} }
        let p = lhs.data!.assumingMemoryBound(to: UInt8.self), q = rhs.data!.assumingMemoryBound(to: UInt8.self)
        var count = 0, total = 0, left = w, top = h, right = 0, bottom = 0
        for y in 0..<h {
            if y % 32 == 0 { try Task.checkCancellation() }
            for x in 0..<w {
                let inA = x < a.width && y < a.height, inB = x < b.width && y < b.height
                if !inA && !inB { continue }
                total += 1
                let i = (y*w+x)*4
                var different = inA != inB
                for c in 0..<4 where abs(Int(p[i+c])-Int(q[i+c])) > tolerance { different = true; break }
                if different {
                    count += 1
                    left = min(left,x); right = max(right,x); top = min(top,y); bottom = max(bottom,y)
                    p[i] = 255; p[i+1] = inA && inB ? 45 : 178; p[i+2] = 78; p[i+3] = 255
                } else {
                    let gray = UInt8((Int(p[i])+Int(p[i+1])+Int(p[i+2]))/9 + 25)
                    p[i] = gray; p[i+1] = gray; p[i+2] = gray; p[i+3] = 255
                }
            }
        }
        let bounds = count > 0 ? CGRect(x: left, y: top, width: right-left+1, height: bottom-top+1) : nil
        return PixelDiff(image: try ToolImage.finish(lhs, name: "像素差异"), changed: count, compared: total, bounds: bounds)
    }
}
