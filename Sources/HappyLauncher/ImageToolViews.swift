import SwiftUI

struct ToolsHeading: View {
    let model: LauncherModel
    let section: ManagementSection
    let subtitle: String
    var body: some View {
        let feature = model.registry.features.first { $0.id == section }
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if let family = section.family {
                    ToolNavigation(model: model, family: family)
                } else {
                    LauncherHeading(title: feature?.title ?? "", icon: feature?.icon ?? "wand.and.stars")
                }
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            ScreenPin(model, section.rawValue, "tool")
        }
    }
}

struct ShotWorkspace: View {
    @ObservedObject var studio: ImageStudio
    @ObservedObject var hotKey: GlobalHotKey
    private var model: LauncherModel { studio.model }
    @State private var shortcuts = false
    var body: some View {
        VStack(spacing: 14) {
            ToolsHeading(model: model, section: .shots, subtitle: "截图后自动贴在桌面。拖入图片也可标注、取色或在本机提取文字。")
            HStack {
                Button("区域截图", systemImage: "viewfinder") { studio.capture() }
                    .buttonStyle(LauncherActionStyle()).disabled(studio.capturing)
                Menu("其他截图") {
                    Button("选择窗口") { studio.capture(.window) }
                    Button("滚动长截图…") { studio.scrolling.begin() }
                    Button("主屏全屏") { studio.capture(.screen) }
                    Button("截图并识字") { studio.capture(forOCR: true) }
                    Button("屏幕录制权限…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }
                }.fixedSize().disabled(studio.capturing)
                Button("打开图片…") { studio.choose() }
                Button("粘贴图片") { studio.paste() }
                Spacer()
                Button(hotKey.shotChoice.title, systemImage: "keyboard") { shortcuts.toggle() }
                    .popover(isPresented: $shortcuts) { DictationShortcutControl(hotKey: hotKey, shot: true).padding(20).frame(width: 470).launcherPresentation() }
            }
            if !hotKey.shotError.isEmpty { Text(hotKey.shotError).foregroundStyle(.orange) }
            HStack(spacing: 15) {
                VStack(spacing: 10) {
                    if let image = studio.current {
                        HStack {
                            Text(image.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(image.dimensions).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Picker("标注", selection: $studio.tool) {
                            ForEach(ToolImage.Mark.allCases, id: \.self) { Text($0.rawValue) }
                        }.labelsHidden().pickerStyle(.segmented)
                        MarkCanvas(studio: studio, image: image).id(image.id)
                        HStack {
                            Button("贴图", systemImage: "pin.fill") { studio.pin(image) }
                            Button("复制") { studio.copy(image) }
                            ImageExportMenu(studio: studio, image: image)
                            Spacer()
                            Button { model.handoff.receive([.init(.image(image),"图片工具")]) } label: { Image(systemName:"tray.and.arrow.down") }.help("加入接力盘")
                            Menu("对比与拼接") {
                                Button("设为左图 A") { studio.left = image; model.manage(.imageCompare) }
                                Button("设为右图 B") { studio.right = image; model.manage(.imageCompare) }
                            }.fixedSize()
                        }
                    } else {
                        ContentUnavailableView("截取或拖入图片", systemImage: "rectangle.dashed.badge.record",
                            description: Text("区域截图时按空格切换窗口选择，Esc 取消。\n原图与编辑步骤只保留在本次会话中。"))
                    }
                }.padding(14).frame(maxWidth: .infinity,maxHeight: .infinity)
                    .launcherCard(radius: 16)
                    .dropDestination(for: URL.self) { urls,_ in studio.load(urls); return !urls.isEmpty }
                VStack(alignment: .leading, spacing: 12) {
                    Label("文字识别", systemImage: "text.viewfinder").font(.headline)
                    Text("本机处理 · 简体中文、繁体中文、英文").font(.caption).foregroundStyle(.secondary)
                    Button(studio.reading ? "正在识别…" : "识别当前图片", systemImage: "viewfinder") {
                        if let image = studio.current { studio.read(image) }
                    }.disabled(studio.current == nil || studio.reading)
                    VoiceTextEditor(text: $studio.transcript).font(.body).lineSpacing(4).padding(6)
                        .scrollContentBackground(.hidden).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        .disabled(studio.reading)
                    Text("\(studio.transcript.count) 字符 · 识别结果可以直接修改").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("复制") { model.copy(studio.transcript); studio.message = "已复制文字" }
                        Button("存便签") {
                            model.manage(.notes, objectID: model.store.createNote(title: "图片文字", text: studio.transcript))
                        }.disabled(model.store.isReadOnly)
                        Button("接力") { model.handoff.addText(studio.transcript,source:"图片识字") }
                        Button("文本工具") { model.textTools.receive(studio.transcript); model.manage(.textTools) }
                    }.disabled(studio.transcript.isEmpty || studio.reading).controlSize(.small)
                }.padding(16).frame(width: 278).launcherCard(radius: 16)
            }
            if !studio.message.isEmpty { Text(studio.message).font(.callout).textSelection(.enabled).lineLimit(2) }
            HStack {
                Text("本次会话").font(.headline)
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(studio.history) { image in
                            Button { studio.select(image, add: false) } label: {
                                Image(decorative: image.cg, scale: 1).resizable().scaledToFit().frame(width: 76,height: 48)
                                    .background(.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(studio.current?.id == image.id ? Color.launcherAccent : .clear, lineWidth: 2))
                            }.buttonStyle(.plain).help(image.name + " · " + image.dimensions)
                        }
                    }.padding(3)
                }
                Button("清空") { studio.clear() }.disabled(studio.history.isEmpty)
            }.frame(height: 60)
        }.padding(24)
    }
}

private struct MarkCanvas: View {
    @ObservedObject var studio: ImageStudio
    let image: ToolImage
    @State private var stroke: DragGesture.Value?
    var body: some View {
        GeometryReader { proxy in
            let factor = min(proxy.size.width/image.size.width, proxy.size.height/image.size.height)
            ZStack {
                Image(decorative: image.cg, scale: 1).resizable()
                if let stroke, studio.tool != .none {
                    let start = stroke.startLocation, end = stroke.location
                    Path { path in
                        if studio.tool == .arrow { path.move(to: start); path.addLine(to: end) }
                        else { path.addRect(CGRect(x: min(start.x,end.x), y: min(start.y,end.y), width: abs(end.x-start.x), height: abs(end.y-start.y))) }
                    }.stroke(.red, style: StrokeStyle(lineWidth: 2, dash: [5,3]))
                }
            }
            .frame(width: max(1,image.size.width * factor),height: max(1,image.size.height * factor))
            .clipped().contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { stroke = $0 }.onEnded { drag in
                stroke = nil
                guard factor > 0, studio.tool != .none else { return }
                let a = CGPoint(x: drag.startLocation.x/factor, y: drag.startLocation.y/factor)
                let b = CGPoint(x: drag.location.x/factor, y: drag.location.y/factor)
                do {
                    if studio.tool == .color {
                        let code = try image.hex(x: min(image.width-1, Int(a.x)), y: min(image.height-1,Int(a.y)))
                        studio.model.copy(code); studio.message = "已复制颜色 " + code
                    } else { studio.select(try image.marked(studio.tool, from: a, to: b)) }
                } catch { studio.message = error.localizedDescription }
            })
            .position(x: proxy.size.width/2, y: proxy.size.height/2)
        }.background(.black.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }
}

enum PictureMode: String, CaseIterable {
    case split = "并排", wipe = "滑动", blend = "叠加", diff = "像素差异", scroll = "长图拼接"
}

struct ImageComparisonView: View {
    @ObservedObject var studio: ImageStudio
    private var mode: PictureMode { studio.comparisonMode }
    private var ratio: Double { studio.ratio }
    private var zoom: Double { studio.zoom }
    var body: some View {
        VStack(spacing: 14) {
            ToolsHeading(model: studio.model, section: .imageCompare, subtitle: "原始像素左上对齐。拖入两张图片，或分别截取设计稿与实际画面。")
            HStack {
                input(true)
                Button {
                    let a = studio.left; studio.left = studio.right; studio.right = a
                } label: { Image(systemName: "arrow.left.arrow.right") }.help("交换两侧")
                input(false)
            }
            HStack {
                Picker("对比", selection: $studio.comparisonMode) {
                    ForEach(PictureMode.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 430)
                Spacer()
                if mode != .scroll {
                    Button("适应") { studio.zoom = 1 }
                    Button { studio.zoom = max(1,zoom/2) } label: { Image(systemName: "minus.magnifyingglass") }
                    Text("\(Int(zoom))×").monospacedDigit()
                    Button { studio.zoom = min(16,zoom*2) } label: { Image(systemName: "plus.magnifyingglass") }
                }
            }
            if let a = studio.left, let b = studio.right {
                if mode == .scroll {
                    HStack {
                        Text("A 在上，B 在下 · 跳过 B 顶部")
                        TextField("行数", value: $studio.overlap, format: .number).frame(width: 80)
                        Text("像素")
                        Spacer()
                        Button("生成长图并编辑") {
                            do {
                                studio.select(try a.appending(b,overlap: studio.overlap))
                                studio.model.manage(.shots)
                            } catch { studio.diffMessage = error.localizedDescription }
                        }.buttonStyle(LauncherActionStyle())
                    }
                } else if mode == .diff {
                    HStack {
                        Text("通道容差 \(Int(studio.tolerance))").monospacedDigit()
                        Slider(value: $studio.tolerance, in: 0...255, step: 1).frame(maxWidth: 180)
                        Button(studio.comparing ? "比较中…" : "计算差异") { studio.compare() }.disabled(studio.comparing)
                        Spacer()
                        if let diff = studio.diff {
                            Text(diff.summary).font(.callout).textSelection(.enabled)
                            Button { studio.model.handoff.receive([.init(.image(diff.image),diff.summary)]) } label: { Image(systemName:"tray.and.arrow.down") }.help("差异图加入接力盘")
                            Button("保存差异图") { studio.save(diff.image) }
                        }
                    }
                } else if mode != .split {
                    HStack {
                        Text(mode == .wipe ? "分割位置" : "B 不透明度")
                        Slider(value: $studio.ratio, in: 0...1)
                        Text("\(Int(ratio*100))%").monospacedDigit()
                    }
                }
                comparison(a,b)
                if mode == .diff {
                    let box = studio.diff?.bounds
                    Text("红色为内容变化，黄色为尺寸差异。" + (box.map { "  差异范围  x \(Int($0.minX))  y \(Int($0.minY))  ·  \(Int($0.width)) × \(Int($0.height))" } ?? ""))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                ContentUnavailableView("选择 A 和 B 两张图片", systemImage: "rectangle.split.2x1",
                                       description: Text("可使用上方入口选图、粘贴或截图，也可以把两个图片文件一起拖到这里。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .launcherCard()
                    .dropDestination(for: URL.self) { urls,_ in studio.load(urls,side: studio.left == nil); return !urls.isEmpty }
            }
            if !studio.diffMessage.isEmpty { Text(studio.diffMessage).foregroundStyle(.orange) }
        }.padding(24)
            .onChange(of: mode) { _, value in if value == .diff && studio.diff == nil { studio.compare() } }
            .onChange(of: studio.left?.id) { _, _ in if mode == .diff { studio.compare() } }
            .onChange(of: studio.right?.id) { _, _ in if mode == .diff { studio.compare() } }
    }

    private func input(_ left: Bool) -> some View {
        let image = left ? studio.left : studio.right
        return HStack(spacing: 10) {
            if let image {
                Image(decorative: image.cg, scale: 1).resizable().scaledToFit().frame(width: 55,height: 52)
            } else {
                Text(left ? "A" : "B").font(.title.bold()).foregroundStyle(.secondary).frame(width: 55,height: 52)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(image.map { $0.name + " · " + $0.dimensions } ?? (left ? "左图 A" : "右图 B")).lineLimit(1).truncationMode(.middle)
                HStack {
                    Button("打开…") { studio.choose(compare: left) }
                    Button("粘贴") { studio.paste(side: left) }
                    Button("截取") { studio.capture(side: left) }.disabled(studio.capturing)
                    Menu("会话") {
                        if let image {
                            Button("在截图与贴图中编辑") {
                                if image.id != studio.current?.id { studio.select(image) }
                                studio.model.section = .shots
                            }
                            Divider()
                        }
                        ForEach(studio.history) { item in
                            Button(item.name + " · " + item.dimensions) { studio.assign(item,leftSide: left) }
                        }
                        Divider()
                        Button("清除此侧") { if left { studio.left = nil } else { studio.right = nil } }
                    }.fixedSize()
                }.controlSize(.small)
            }
            Spacer(minLength: 0)
        }.padding(11).frame(maxWidth: .infinity).launcherCard(radius: 13)
            .dropDestination(for: URL.self) { urls,_ in studio.load(urls,side: left); return !urls.isEmpty }
    }

    @ViewBuilder private func comparison(_ a: ToolImage, _ b: ToolImage) -> some View {
        GeometryReader { geo in
            let area = CGSize(width: max(a.width,b.width), height: max(a.height,b.height))
            let scale: CGFloat = min(geo.size.width / area.width / CGFloat(mode == .split ? 2 : 1), geo.size.height / area.height) * CGFloat(zoom)
            let w = max(1, area.width*scale), h = max(1, area.height*scale)
            ScrollView([.horizontal,.vertical]) {
                Group {
                    switch mode {
                    case .split:
                        HStack(spacing: 0) { raster(a,w,h,scale); raster(b,w,h,scale) }
                    case .wipe:
                        ZStack(alignment: .leading) {
                            raster(b,w,h,scale)
                            raster(a,w,h,scale).background(Color(white: 0.11)).mask(alignment: .leading) {
                                Rectangle().frame(width: w*ratio)
                            }
                            Rectangle().fill(Color.launcherAccent).frame(width: 2,height: h).offset(x: w*ratio)
                        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged {
                            studio.ratio = max(0,min(1,$0.location.x/w))
                        })
                    case .blend: ZStack { raster(a,w,h,scale); raster(b,w,h,scale).opacity(ratio) }
                    case .diff:
                        if let diff = studio.diff { raster(diff.image,w,h,scale) }
                        else { Text(studio.comparing ? "正在对比像素…" : "点击计算差异").foregroundStyle(.white) }
                    case .scroll:
                        VStack(spacing: 0) {
                            Image(decorative: a.cg, scale: 1).resizable().scaledToFit()
                            Image(decorative: b.cg, scale: 1).resizable().scaledToFit()
                                .padding(.top, -geo.size.width * CGFloat(max(0,min(b.height-1,studio.overlap))) / b.size.width)
                                .clipped()
                        }.frame(width: geo.size.width)
                    }
                }.frame(minWidth: geo.size.width,minHeight: geo.size.height)
            }
        }.background(Color(white: 0.11),in: RoundedRectangle(cornerRadius: 12)).clipped()
    }
    private func raster(_ image: ToolImage, _ w: CGFloat, _ h: CGFloat, _ scale: CGFloat) -> some View {
        Image(decorative: image.cg, scale: 1).resizable().interpolation(.none)
            .frame(width: image.size.width*scale, height: image.size.height*scale)
            .frame(width: w,height: h, alignment: .topLeading)
    }
}


struct UtilityCard: View {
    let model: LauncherModel
    let section: ManagementSection
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch section {
            case .shots:
                Text("截取区域后自动贴在桌面").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("截图") { model.studio.capture() }
                    Button("截图识字") { model.studio.capture(forOCR: true) }
                    Button("打开") { model.manage(.shots) }
                }
            case .imageCompare:
                Text("并排、滑动、叠加、像素差异").font(.caption).foregroundStyle(.secondary)
                Button("打开图片比较") { model.manage(.imageCompare) }
            case .batch:
                Text("改名、图片、文本、ZIP 与 PDF").font(.caption).foregroundStyle(.secondary)
                Button("打开批量处理") { model.manage(.batch) }
            default:
                Text("去重、排序、替换和格式转换").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("打开文本工具") { model.manage(.textTools) }
                    Button("粘贴处理") {
                        if let text = NSPasteboard.general.string(forType: .string) { model.textTools.receive(text) }
                        model.manage(.textTools)
                    }
                }
            }
        }.controlSize(.small)
    }
}


private struct ImageExportMenu: View {
    @ObservedObject var studio: ImageStudio
    let image: ToolImage
    @State private var options = false
    @State private var jpeg = false
    @State private var longest = 0
    @State private var quality = 0.88

    var body: some View {
        Menu("另存") {
            Button("原尺寸 PNG…") { studio.save(image) }
            Button("缩放与转码…") { options = true }
        }.fixedSize()
        .popover(isPresented: $options) {
            VStack(alignment: .leading, spacing: 14) {
                Text("导出图片 · " + image.dimensions).font(.headline)
                Picker("格式", selection: $jpeg) {
                    Text("PNG").tag(false)
                    Text("JPEG").tag(true)
                }.pickerStyle(.segmented)
                TextField("最长边（像素）", value: $longest, format: .number)
                    .textFieldStyle(.roundedBorder)
                Text("0 保留原尺寸，仅缩小。JPEG 使用白色背景。").font(.caption).foregroundStyle(.secondary)
                if jpeg { Slider(value: $quality, in: 0.1...1) { Text("质量 \(Int(quality * 100))%") } }
                Button("选择保存位置…") {
                    options = false
                    studio.save(image, jpeg: jpeg, longest: longest, quality: quality)
                }.disabled(!(0...32000).contains(longest))
            }.padding(20).frame(width: 340).launcherPresentation()
        }
    }
}
