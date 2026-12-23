import SwiftUI

func diskSize(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func diskShare(_ bytes: Int64, _ total: Int64) -> String {
    guard total > 0 else { return "0%" }
    let percent = Double(bytes) / Double(total) * 100
    return percent > 0 && percent < 0.1 ? "<0.1%" : String(format: "%.1f%%", percent)
}

struct DiskTile {
    let part: DiskPart
    let shape: Path
    let label: CGRect?
    let depth: Int
    let color: Color
    var sector: Sector?

    struct Sector {
        let center: CGPoint
        let radii: Range<CGFloat>
        let angles: Range<Double>
    }

    func contains(_ point: CGPoint) -> Bool {
        guard let sector else { return shape.contains(point) }
        // Path.contains can report false hits inside the hole on an arc's
        // horizontal seam. Use the same polar bounds we drew instead.
        let dx = point.x - sector.center.x, dy = point.y - sector.center.y
        guard sector.radii.contains(hypot(dx, dy)) else { return false }
        let angle = atan2(dy, dx)
        return sector.angles.contains(angle < 0 ? angle + 2 * .pi : angle)
    }

    static func color(_ rank: Int, depth: Int = 0, branch: Int = 0) -> Color {
        let hues = [0.37, 0.56, 0.70, 0.09, 0.88, 0.47, 0.015, 0.20, 0.62, 0.79]
        let hue = hues[rank % hues.count] + Double(depth) * 0.026 + Double(branch % 4) * 0.011
        return Color(hue: hue.truncatingRemainder(dividingBy: 1), saturation: 0.66 - Double(depth) * 0.058,
                     brightness: min(0.99, 0.87 + Double(depth) * 0.03))
    }

    static func layout(_ parts: [DiskPart], in frame: CGRect, radial: Bool) -> [Self] {
        let radius = min(frame.width, frame.height) / 2
        guard radius > 0 else { return [] }
        var tiles: [Self] = []
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let hole = radius * 0.26
        func levels(_ items: [DiskPart]) -> Int {
            items.isEmpty ? 0 : 1 + (items.map { levels($0.children) }.max() ?? 0)
        }
        let ringWidth = (radius - hole) / CGFloat(max(1, radial ? levels(parts) : 1))
        func rings(_ items: [DiskPart], start: Double, span: Double, depth: Int, rank: Int?) {
            let total = items.reduce(0.0) { $0 + Double($1.bytes) }
            var angle = start
            let inner = hole + ringWidth * CGFloat(depth)
            let outer = inner + ringWidth
            for part in items {
                let width = span * Double(part.bytes) / total
                defer { angle += width }
                guard width * outer >= 0.7 else { continue }
                var path = Path()
                path.addArc(center: center, radius: outer, startAngle: .radians(angle),
                            endAngle: .radians(angle + width), clockwise: false)
                path.addArc(center: center, radius: inner, startAngle: .radians(angle + width),
                            endAngle: .radians(angle), clockwise: true)
                path.closeSubpath()
                let base = rank ?? part.rank
                let tint = color(base, depth: depth, branch: depth == 0 ? 0 : part.rank)
                tiles.append(Self(part: part, shape: path, label: nil, depth: depth,
                                  color: part.grouped && depth == 0 ? .gray : tint,
                                  sector: Sector(center: center, radii: inner..<outer, angles: angle..<(angle + width))))
                if !part.children.isEmpty {
                    rings(part.children, start: angle, span: width, depth: depth + 1, rank: base)
                }
            }
        }
        // Split the longer side near half the total weight. Only subdivide
        // rectangles that have room for both a header and their children.
        func boxes(_ items: ArraySlice<DiskPart>, _ rect: CGRect, _ depth: Int, _ rank: Int?) {
            guard let part = items.first, min(rect.width, rect.height) > 1 else { return }
            if items.count > 1 {
                let total = items.reduce(0.0) { $0 + Double($1.bytes) }
                var weight = Double(part.bytes)
                var cut = items.startIndex + 1
                while cut < items.endIndex - 1 && weight + Double(items[cut].bytes) / 2 < total / 2 {
                    weight += Double(items[cut].bytes)
                    cut += 1
                }
                let wide = rect.width >= rect.height
                let pair = rect.divided(atDistance: (wide ? rect.width : rect.height) * weight / total,
                                        from: wide ? .minXEdge : .minYEdge)
                boxes(items[..<cut], pair.slice, depth, rank)
                boxes(items[cut...], pair.remainder, depth, rank)
                return
            }
            let area = rect.insetBy(dx: 1, dy: 1)
            guard area.width > 0, area.height > 0 else { return }
            let nested = !part.children.isEmpty && area.width > 95 && area.height > 72 && depth < 2
            let base = rank ?? part.rank
            let tint = color(base, depth: depth, branch: depth == 0 ? 0 : part.rank)
            let label = nested ? area.divided(atDistance: 24, from: .minYEdge).slice : area
            tiles.append(Self(part: part, shape: Path(roundedRect: area, cornerRadius: 4), label: label,
                              depth: depth, color: part.grouped && depth == 0 ? .gray : tint))
            if nested {
                let inside = area.insetBy(dx: 3, dy: 3).divided(atDistance: 21, from: .minYEdge).remainder
                boxes(part.children[...], inside, depth + 1, base)
            }
        }
        if radial { rings(parts, start: 0, span: .pi * 2, depth: 0, rank: nil) }
        else { boxes(parts[...], frame, 0, nil) }
        return tiles
    }
}

struct DiskCharts: View {
    let page: DiskPage
    let radial: Bool
    let selected: String?
    let select: (String?) -> Void
    let open: ([DiskEntry]) -> Void
    @State private var hovered: DiskPart?

    var body: some View {
        GeometryReader { proxy in
            let frame = CGRect(origin: .zero, size: proxy.size)
            let tiles = DiskTile.layout(page.parts, in: frame.insetBy(dx: 6, dy: 6), radial: radial)
            let active = hovered?.route.first?.path ?? selected
            ZStack {
                Canvas { context, _ in
                    for tile in tiles {
                        let highlight = active == nil || active == tile.part.route.first?.path
                        let color = tile.color.opacity(highlight ? 1 : 0.38)
                        context.fill(tile.shape, with: .color(color))
                        if radial {
                            context.stroke(tile.shape, with: .color(Color(white: 0.12)), lineWidth: 0.85)
                        } else if let label = tile.label, label.width > 44, label.height > 17 {
                            drawLabel(tile.part, in: label, context: context)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase {
                        let next = hit(point, tiles)
                        if next?.route.last?.path != hovered?.route.last?.path || next?.title != hovered?.title {
                            hovered = next
                        }
                    } else { hovered = nil }
                }
                .onChange(of: radial) { hovered = nil }
                .onTapGesture(coordinateSpace: .local) { point in
                    let part = hit(point, tiles)
                    if NSApp.currentEvent?.clickCount == 2, let part, !part.route.isEmpty {
                        open(part.route)
                    } else {
                        select(part?.route.first?.path)
                    }
                }
                if radial {
                    let diameter = max(1, min(frame.width, frame.height) - 12) * 0.25
                    Button { open([]) } label: {
                        VStack(spacing: 3) {
                            Text(diskSize(hovered?.bytes ?? page.total))
                                .font(.system(size: min(22, diameter * 0.18), weight: .semibold))
                                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
                            Text(hovered.map { diskShare($0.bytes, page.total) } ?? (page.trail.count > 1 ? "↑ 上一级" : "已扫描"))
                                .font(.caption2).foregroundStyle(.secondary)
                        }.frame(width: diameter, height: diameter).contentShape(Circle())
                    }.buttonStyle(.plain).help(page.trail.count > 1 ? "返回上一级" : "当前扫描范围")
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let hovered {
                    let path = hovered.route.map(\.name) + (hovered.grouped ? [hovered.title] : [])
                    Text("\(path.joined(separator: " / "))   ·   \(diskSize(hovered.bytes))   ·   \(diskShare(hovered.bytes, page.total))")
                        .lineLimit(1).truncationMode(.middle).font(.callout.weight(.medium))
                        .foregroundStyle(.white).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 7))
                        .padding(6).allowsHitTesting(false)
                }
            }
        }
    }

    private func hit(_ point: CGPoint, _ tiles: [DiskTile]) -> DiskPart? {
        tiles.last { $0.contains(point) }?.part
    }

    private func drawLabel(_ part: DiskPart, in rect: CGRect, context: GraphicsContext) {
        var ctx = context
        ctx.clip(to: Path(rect))
        let size = diskSize(part.bytes)
        let font = Font.system(size: 11, weight: .semibold)
        let width = rect.width - 10
        func line(_ value: String, y: CGFloat) {
            var label = String(value.prefix(Int(width / 3)))
            var text = ctx.resolve(Text(label).font(font).foregroundColor(.black))
            while text.measure(in: CGSize(width: 10000, height: 16)).width > width && !label.isEmpty {
                label.removeLast()
                text = ctx.resolve(Text(label + "…").font(font).foregroundColor(.black))
            }
            ctx.draw(text, at: CGPoint(x: rect.minX + 5, y: y), anchor: .topLeading)
        }
        let hasSecondLine = rect.height >= 38
        line(!hasSecondLine && rect.width > 150 ? part.title + " · " + size : part.title, y: rect.minY + 4)
        if hasSecondLine { line(size, y: rect.minY + 19) }
    }
}
