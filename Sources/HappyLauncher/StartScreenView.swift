import AppKit
import SwiftUI

struct GridCell: Equatable {
    var column: Int
    var row: Int
    var columns: Int
    var rows: Int
}

enum CardGridPacking {
    static func finiteWidth(_ proposed: CGFloat?) -> CGFloat {
        guard let proposed, proposed.isFinite else { return 960 }
        return min(16384, max(144, proposed))
    }
    static func pack(_ sizes: [CardSize], columns: Int) -> [GridCell] {
        let columns = max(columns, 1)
        var occupied = Set<Int>()
        var result: [GridCell] = []
        // Never backfill a hole before the previous card. On mixed-size
        // grids that would visually undo a user's explicit ordering.
        var cursor = 0
        for size in sizes {
            let width = min(size.columns, columns)
            var row = cursor / columns
            var location: GridCell?
            while location == nil {
                for column in 0...(columns - width) where row * columns + column >= cursor {
                    let cells = (row..<(row + size.rows)).flatMap { r in (column..<(column + width)).map { r * columns + $0 } }
                    if cells.allSatisfy({ !occupied.contains($0) }) {
                        occupied.formUnion(cells)
                        cursor = row * columns + column + width
                        location = GridCell(column: column, row: row, columns: width, rows: size.rows)
                        break
                    }
                }
                row += 1
            }
            result.append(location!)
        }
        return result
    }
}

private struct CardSizeKey: LayoutValueKey { static let defaultValue = CardSize.medium }

struct CardGridGeometry {
    let frames: [CGRect]
    let size: CGSize

    init(width proposed: CGFloat?, sizes: [CardSize]) {
        let width = CardGridPacking.finiteWidth(proposed)
        let spacing: CGFloat = 16
        let columns = max(1, Int((width + spacing) / 160))
        let step = (width + spacing) / CGFloat(columns)
        frames = CardGridPacking.pack(sizes, columns: columns).map { cell in
            CGRect(x: CGFloat(cell.column) * step, y: CGFloat(cell.row) * step,
                   width: CGFloat(cell.columns) * step - spacing, height: CGFloat(cell.rows) * step - spacing)
        }
        size = CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func destination(at point: CGPoint) -> Int? {
        if point.y >= size.height { return frames.indices.last }
        if point.y < 0 { return frames.indices.first }
        func distance(_ rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - point.x, point.x - rect.maxX, 0)
            let dy = max(rect.minY - point.y, point.y - rect.maxY, 0)
            return dx * dx + dy * dy
        }
        return frames.indices.min { distance(frames[$0]) < distance(frames[$1]) }
    }
}

struct CardGridLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CardGridGeometry(width: proposal.width, sizes: subviews.map { $0[CardSizeKey.self] }).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = CardGridGeometry(width: bounds.width, sizes: subviews.map { $0[CardSizeKey.self] })
        for (view, frame) in zip(subviews, grid.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}

extension CardSize {
    func resized(by delta: CGSize) -> CardSize {
        let threshold: CGFloat = 36
        switch self {
        case .medium:
            return delta.height >= threshold ? .large : self
        case .large:
            if delta.width >= threshold { return .extraLarge }
            return delta.height <= -threshold ? .medium : self
        case .extraLarge:
            if delta.width <= -threshold { return .large }
            return delta.height >= threshold ? .doubleExtraLarge : self
        case .doubleExtraLarge:
            return delta.height <= -threshold ? .extraLarge : self
        }
    }
}

private struct StartCardGrid: View {
    let cards: [CardPlacement]
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @State private var width: CGFloat = 0
    @GestureState private var drag: (id: String, value: DragGesture.Value)?

    private func move(_ card: CardPlacement) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("startGrid"))
            .updating($drag) { value, state, _ in
                if !store.isReadOnly { state = (card.id, value) }
            }
            .onEnded { value in
                guard model.startVisible, !store.isReadOnly else { return }
                let grid = CardGridGeometry(width: width, sizes: cards.map(\.size))
                guard let index = grid.destination(at: value.location) else { return }
                store.moveCard(card.id, to: index, in: cards)
            }
    }

    // Hit-test the original slots so a stationary pointer cannot oscillate
    // between targets when cards of different sizes flow around the preview.
    private var preview: (cards: [CardPlacement], offset: CGSize) {
        guard let drag, let source = cards.firstIndex(where: { $0.id == drag.id }) else { return (cards, .zero) }
        let grid = CardGridGeometry(width: width, sizes: cards.map(\.size))
        guard let target = grid.destination(at: drag.value.location), target != source else {
            return (cards, drag.value.translation)
        }
        var ordered = cards
        ordered.insert(ordered.remove(at: source), at: target)
        let destination = CardGridGeometry(width: width, sizes: ordered.map(\.size)).frames[target]
        let origin = grid.frames[source]
        return (ordered, CGSize(width: drag.value.translation.width + origin.minX - destination.minX,
                                height: drag.value.translation.height + origin.minY - destination.minY))
    }

    var body: some View {
        let layout = preview
        CardGridLayout {
            ForEach(layout.cards) { card in
                let moving = drag?.id == card.id
                StartCardView(card: card, model: model, store: store, move: move(card))
                    .opacity(moving ? 0.85 : 1)
                    .offset(moving ? layout.offset : .zero)
                    .background {
                        if moving {
                            RoundedRectangle(cornerRadius: 19)
                                .strokeBorder(Color.launcherAccent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                .background(Color.launcherAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 19))
                        }
                    }
                    .zIndex(moving ? 1 : 0)
                    .id(card.id)
            }
        }
        .coordinateSpace(name: "startGrid")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct DesktopBlur: NSViewRepresentable {
    let dark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .fullScreenUI
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        // Leave some of the live desktop visible under the material. A fully
        // opaque blur erases window outlines, particularly on white documents.
        view.alphaValue = dark ? 0.82 : 0.78
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}

struct StartScreenView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var commands: LauncherViewModel
    let onClose: () -> Void
    @ObservedObject private var center: SearchCenter
    init(model: LauncherModel, store: WorkspaceStore, commands: LauncherViewModel, onClose: @escaping () -> Void) {
        self.model = model
        self.store = store
        self.commands = commands
        self.onClose = onClose
        self.center = model.finder
    }
    private var searching: Bool {
        model.startVisible && !center.cardsOnly && (!model.search.isEmpty || center.scope != .all)
    }
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var visibleCards: [CardPlacement] {
        let words = model.search.split(whereSeparator: \.isWhitespace).map(String.init)
        return store.activeCards.filter { card in
            if words.isEmpty { return true }
            let text = model.searchableText(for: card)
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 36).padding(.top, 36).padding(.bottom, 26)
            if searching {
                SearchResults(center: center)
                    .padding(.top, 14)
                    .frame(maxWidth: 920)
                    .launcherPanel(radius: 21)
                    .padding(.horizontal, 28).padding(.bottom, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        let cards = visibleCards
                        Group {
                            if cards.isEmpty { emptyState.frame(maxWidth: .infinity) }
                            else { StartCardGrid(cards: cards, model: model, store: store) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 36).padding(.top, 8).padding(.bottom, 36)
                    }
                    .onChange(of: model.startVisible) { _, visible in
                        if visible, let id = model.highlightedCard { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: model.highlightedCard) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                    .onChange(of: model.search) { _, query in
                        if !query.isEmpty, let first = visibleCards.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
            }
            if !searching { HandoffDock(center:model.handoff) }
            if commands.isRunning || !commands.outputText.isEmpty {
                HStack {
                    if commands.isRunning {
                        ProgressView().controlSize(.small)
                        Button(commands.cancellationRequested ? "取消中…" : "取消运行") { commands.cancelRun() }.disabled(commands.cancellationRequested)
                    }
                    Label(commands.statusText, systemImage: "terminal").lineLimit(1)
                    Spacer()
                    Button("查看运行输出") {
                        if let card = visibleCards.first(where: { $0.kind == "command" && $0.sourceID == commands.lastRunCommandID }),
                           commands.output(for: card.sourceID) != nil {
                            commands.showOutput(on: card.id)
                            model.highlightedCard = card.id
                        } else {
                            model.manage(.commands, objectID: commands.lastRunCommandID)
                        }
                    }
                }.font(.callout).padding(.horizontal, 36).padding(.vertical, 12)
            }
            if !store.errorMessage.isEmpty || !model.notice.isEmpty {
                StatusBarView(model: model, store: store)
            }
        }
        .frame(maxWidth: 1416)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ZStack {
                if !reduceTransparency { DesktopBlur(dark: dark) }
                LauncherBackdrop().opacity(reduceTransparency ? 1 : 0.84)
            }.ignoresSafeArea()
        }
        .onAppear { searchFocused = true }
        .onChange(of: center.focus) { _, _ in
            if model.startVisible { searchFocused = true }
        }
        .onChange(of: model.search) { _, value in
            if model.startVisible && !center.cardsOnly && center.text != value { center.text = value }
        }
        .onChange(of: center.text) { _, value in
            if model.startVisible && !center.cardsOnly && model.search != value { model.search = value }
        }
        .onChange(of: model.focusToken) { _, _ in searchFocused = true }
        .onChange(of: store.activeWorkspace.id) { _, _ in
            model.search = ""
            model.highlightedCard = nil
            searchFocused = true
        }
        .modifier(LauncherPresentations(model: model, commands: commands, isStart: true))
    }

    private func createNote() {
        searchFocused = false
        model.newNote(onScreen: true)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(store.data.workspaces) { space in
                    Button(space.name) { store.update { $0.activeWorkspaceID = space.id } }
                        .disabled(store.isReadOnly || space.id == store.activeWorkspace.id)
                }
                Divider()
                Button("管理工作空间…") { model.manage(.workspace) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2.fill").font(.title2).foregroundStyle(Color.launcherAccent)
                    Text(store.activeWorkspace.name).font(.system(size: 23, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(maxWidth: 224, alignment: .leading).help("切换工作空间")
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.launcherAccent)
                VoiceTextField(center.cardsOnly ? "筛选本屏卡片" : "搜索应用、文件、窗口、便签…", text: Binding(get: { model.search }, set: {
                    model.search = $0
                    if !center.cardsOnly { center.text = $0 }
                }))
                    .textFieldStyle(.plain).focused($searchFocused)
                Button(center.cardsOnly ? "仅本屏" : "全局") {
                    center.cardsOnly.toggle()
                    center.scope = .all
                    center.text = center.cardsOnly ? "" : model.search
                    searchFocused = true
                }.font(.caption.weight(.medium)).fixedSize()
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.primary.opacity(0.09), in: Capsule()).help("切换全局搜索与当前卡片筛选")
                if !model.search.isEmpty || center.scope != .all {
                    Button { model.search = ""; center.text = ""; center.scope = .all; searchFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                        .help("清空搜索")
                }
            }
            .font(.system(size: 15))
            .padding(.horizontal, 16).frame(maxWidth: 456, minHeight: 44)
            .background(Color.launcherPanel.opacity(0.75), in: Capsule())
            .overlay(Capsule().strokeBorder(searchFocused ? Color.launcherAccent.opacity(0.65) : Color.launcherLine))
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                tool("区域截图并贴图", "viewfinder") { model.studio.capture() }
                tool("小乐快捷操作", "face.smiling") { model.desktop.togglePalette() }
                tool("任务中心", "list.bullet.rectangle") { model.desktop.show(.tasks) }
                tool("音乐播放器", "music.note") { model.presentMusic?() }
                tool("语音转文字", "mic") { model.presentDictation?() }
                tool("新建便签", "square.and.pencil") { createNote() }
                    .disabled(store.isReadOnly)
                Menu {
                    StartCardChoices(model: model, store: store, commands: commands)
                } label: {
                    Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(width: 36, height: 36).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(store.isReadOnly).help("添加卡片").accessibilityLabel("添加卡片")
                tool("管理中心", "slider.horizontal.3") { model.presentManagement?() }
                Divider().frame(height: 18).padding(.horizontal, 6)
                ThemeSwitch()
                Button(action: onClose) {
                    Text("esc").font(.system(size: 13, weight: .medium, design: .rounded))
                        .frame(width: 40, height: 26)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.28)))
                        .contentShape(Rectangle())
                }.accessibilityLabel("关闭开始屏幕").help("关闭开始屏幕 · Esc")
            }.font(.system(size: 17, weight: .medium))
        }.buttonStyle(.plain)
    }

    private func tool(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 36, height: 36).contentShape(Rectangle())
        }.help(title).accessibilityLabel(title)
    }

    @ViewBuilder private var emptyState: some View {
        if model.search.isEmpty {
            ContentUnavailableView {
                Label("还没有卡片", systemImage: "square.grid.2x2")
            } actions: {
                Menu("添加卡片") {
                    StartCardChoices(model: model, store: store, commands: commands)
                }.fixedSize().disabled(store.isReadOnly)
                Button("新建便签") { createNote() }.disabled(store.isReadOnly)
            }.padding(.top, 80)
        } else {
            ContentUnavailableView("没有匹配的卡片", systemImage: "magnifyingglass").padding(.top, 80)
        }
    }
}

private struct StartCardView<Move: Gesture>: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    let move: Move
    @GestureState private var resize: CGSize?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var hovering = false

    private var icon: String {
        if card.kind == "favorite", let entry = store.data.favorites.first(where: { $0.id == card.sourceID }) {
            return entry.kind.icon
        }
        return model.registry.cards[card.kind]?.icon ?? "questionmark.square"
    }

    var body: some View {
        let size = card.size.resized(by: resize ?? .zero)
        Group {
            if card.kind == "command" {
                front(size).modifier(CommandCardFaces(card: card, model: model, commands: model.commands))
            } else {
                front(size)
            }
        }
        .layoutValue(key: CardSizeKey.self, value: size)
    }

    @ViewBuilder private func front(_ size: CardSize) -> some View {
        let selected = model.highlightedCard == card.id
        let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        let dark = scheme == .dark
        let title = model.title(for: card)
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.system(size: 16, weight: .medium))
                        .frame(width: 32, height: 32)
                        .foregroundStyle(Color.launcherAccent)
                        .background(Color.launcherAccent.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                    Text(title).font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .gesture(move.exclusively(before: TapGesture().onEnded { model.manage(card) }))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { model.manage(card) }
                .help(title + (store.isReadOnly ? " · 在管理中心打开" : " · 拖动排序，点击在管理中心打开"))
                if let floatingID = card.floatingID {
                    Button { model.desktop.show(floatingID) } label: {
                        Image(systemName: "pip.enter").frame(width: 22, height: 24)
                    }.buttonStyle(.plain).help("悬浮到桌面").accessibilityLabel("悬浮到桌面")
                }
                if model.registry.cards[card.kind] != nil {
                    CardSizePicker(selection: size) { store.resizeCard(card.id, to: $0) }
                        .disabled(store.isReadOnly)
                }
                Menu {
                    if card.kind == "favorite", let entry = store.data.favorites.first(where: { $0.id == card.sourceID }) {
                        FavoriteContextActions(favorite: entry, model: model, store: store, onStartScreen: true)
                    } else {
                        Button("在管理中心打开") { model.manage(card) }
                    }
                    Divider()
                    Button("从屏幕移除") { store.unpin(card.id) }.disabled(store.isReadOnly)
                } label: { Image(systemName: "ellipsis").frame(width: 20, height: 22) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("卡片操作")
            }
            if let definition = model.registry.cards[card.kind] { definition.makeBody(displayCard(size), model) }
            else { MissingCardView(message: "此功能未安装，卡片数据已保留。") }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            shape.fill(Color.launcherPanel.opacity(reduceTransparency ? 1 : hovering ? 0.96 : 0.80))
                .shadow(color: .black.opacity(dark ? 0.14 : 0.06), radius: 8, y: 3)
        }
        .overlay(shape.strokeBorder(selected ? Color.launcherAccent : hovering ? Color.launcherAccent.opacity(0.5) : .launcherLine, lineWidth: selected ? 2 : 1))
        .overlay(alignment: .bottomTrailing) {
            if !store.isReadOnly, model.registry.cards[card.kind] != nil {
                resizeHandle
            }
        }
        .onHover { hovering = $0 }
    }

    private func displayCard(_ size: CardSize) -> CardPlacement {
        var preview = card
        preview.size = size
        return preview
    }

    private var resizeHandle: some View {
        let bothAxes = card.size == .large || card.size == .extraLarge
        return Image(systemName: bothAxes ? "arrow.up.left.and.arrow.down.right" : "arrow.up.and.down")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.primary.opacity(hovering || resize != nil ? 0.85 : 0.38))
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .help("拖动调整卡片尺寸")
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($resize) { value, state, _ in state = value.translation }
                .onEnded { value in
                    guard model.startVisible else { return }
                    store.resizeCard(card.id, to: card.size.resized(by: value.translation))
                })
    }
}

struct MissingCardView: View {
    var message = "原内容已删除，可从屏幕移除此卡片。"
    var body: some View { Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary).frame(maxHeight: .infinity) }
}

struct NoteCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        if store.data.notes.contains(where: { $0.id == card.sourceID }) {
            NoteEditor(id: card.sourceID, store: store, compact: true, onEditorReady: { view in
                guard model.noteToFocus == card.sourceID else { return }
                model.noteToFocus = nil
                if let window = view.window, window.isKeyWindow { window.makeFirstResponder(view) }
            }, copy: { model.copy($0) }).id(card.sourceID)
        } else { MissingCardView() }
    }
}

struct ClipCardContent: View {
    @State private var editing = false
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        if let entry = store.data.clips.first(where: { $0.id == card.sourceID }) {
            if let image = entry.image {
                ClipboardPreview(image: image, store: store, maxPixels: 800)
            } else if editing && entry.retained { RetainedClipEditor(id: entry.id, store: store).id(entry.id) }
            else {
                Text(entry.text).font(.callout).lineLimit(card.size.showsDetails ? 9 : 2).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            HStack {
                Button("复制", systemImage: "doc.on.doc") { model.copy(entry) }.buttonStyle(LauncherActionStyle(compact: true))
                if entry.retained && entry.image == nil { Button(editing ? "完成" : "编辑") { editing.toggle() }.disabled(store.isReadOnly) }
            }
        } else { MissingCardView() }
    }
}

struct FavoriteCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        if let entry = store.data.favorites.first(where: { $0.id == card.sourceID }) {
            Text(entry.currentLocation).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            if entry.availabilityError != nil { Text("资源不可用 · 请重新定位").font(.caption2).foregroundStyle(.orange).lineLimit(1) }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Button("打开") { model.open(entry) }.buttonStyle(LauncherActionStyle(compact: true)).disabled(entry.availabilityError != nil)
                Button { model.copyLocation(entry) } label: { Image(systemName: "doc.on.doc").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).help(entry.isWeb ? "复制链接" : "复制路径")
            }.controlSize(.small)
        } else { MissingCardView() }
    }
}
