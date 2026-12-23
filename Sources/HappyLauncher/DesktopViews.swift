import SwiftUI

extension CardPlacement {
    var floatingID: FloatingID? {
        switch kind {
        case "assistant": .assistant
        case "note": .note(sourceID)
        case "planner","focus","agenda","journal","todo": .planner
        case "handoff": .handoff
        case "activities": .tasks
        case "music": .music
        case "dictation": .dictation
        case "transfers": .transfers
        default: nil
        }
    }
}

struct MusicControls: View {
    let player: MusicPlayer
    var body: some View {
        HStack(spacing: 14) {
            Button { player.step(-1) } label: { Image(systemName: "backward.fill") }
                .disabled(player.current == nil).help("上一首")
            Button { player.toggle() } label: {
                Image(systemName: player.current != nil && player.audio.playing ? "pause.fill" : "play.fill")
                    .foregroundStyle(Color.onLauncherAccent)
                    .frame(width: 30, height: 30).background(Color.launcherAccent, in: Circle())
            }.help(player.current == nil ? "选取本地音频" : "播放或暂停")
            Button { player.step(1) } label: { Image(systemName: "forward.fill") }
                .disabled(player.current == nil).help("下一首")
        }.buttonStyle(.plain).disabled(player.editing)
    }
}

struct MusicCard: View {
    let model: LauncherModel
    let size: CardSize
    var body: some View {
        let player = model.music.player
        if size.showsDetails {
            HStack(spacing: 12) {
                MusicCover(player: player).frame(width: 66, height: 66).clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    Text(player.title).font(.headline).lineLimit(2)
                    Text(player.artist.isEmpty ? "本地音频" : player.artist).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(player.current == nil ? "在播放器打开本地音频，或点下方播放键选择。" : player.currentText)
                .lineLimit(2).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if player.current != nil {
                ProgressView(value: player.audio.position, total: max(0.01, player.audio.duration))
            }
        } else {
            Text(player.current == nil ? "点播放选择本地音频" : player.title).lineLimit(1)
        }
        HStack {
            MusicControls(player: player)
            Spacer()
            Button("播放器") { model.presentMusic?() }.controlSize(.small)
        }
    }
}

struct VoiceCard: View {
    let model: LauncherModel
    @ObservedObject var session: Dictation
    let size: CardSize

    var body: some View {
        Text(session.phase == .ready ? (Privacy.useLocal ? "本机普通话识别" : "停止后确认上传") : session.summary)
            .foregroundStyle(session.phase == .recording ? Color.red : Color.secondary).lineLimit(1)
        if size.showsDetails {
            ScrollView {
                Text(session.phase == .finished ? session.text : session.draft)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        HStack {
            if session.phase == .finished {
                Button("复制") { session.copy() }
                Button("存为便签") { model.saveDictationNote() }.disabled(model.store.isReadOnly)
            }
            if !session.active || session.phase == .recording {
                Button(session.phase == .recording ? "停止并转写" : "开始录音") {
                    if !session.active { model.presentDictation?() }
                    session.toggle()
                }.buttonStyle(LauncherActionStyle())
            }
            if session.active { Button("取消") { session.cancel() } }
            if session.canRetry { Button("重试转写") { session.retry() } }
        }.controlSize(.small)
    }
}

struct FloatingSurface: View {
    let id: FloatingID
    @ObservedObject var desktop: FloatingWindows
    @ObservedObject var store: WorkspaceStore
    private var model: LauncherModel { desktop.model }
    @State private var pinned = true
    @State private var opacity = 100
    private var note: NoteDocument? {
        guard case .note(let key) = id else { return nil }
        return store.data.notes.first { $0.id == key }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                    Text(note?.title ?? id.title).lineLimit(1).font(.headline)
                    Spacer(minLength: 0)
                }.overlay(MusicDragArea().help("拖动窗口"))
                Button {
                    pinned.toggle()
                    desktop.panels[id]?.level = pinned ? .floating : .normal
                } label: { Image(systemName: pinned ? "pin.fill" : "pin") }.help(pinned ? "取消置顶" : "置顶")
                Menu {
                    Menu("不透明度") {
                        ForEach([55, 70, 85, 100], id: \.self) { value in
                            Button((value == opacity ? "✓ " : "") + "\(value)%") {
                                opacity = value
                                desktop.panels[id]?.alphaValue = CGFloat(value) / 100
                            }
                        }
                    }
                    Button("锁定并穿透点击（从菜单栏解锁）") {
                        desktop.panels[id]?.resignKey()
                        desktop.panels[id]?.ignoresMouseEvents = true
                        desktop.objectWillChange.send()
                    }
                    if let note {
                        Button("加入接力盘") { model.handoff.addText(note.text,source:note.title) }
                        Button("贴到开始屏幕…") {
                            model.manage(.notes, objectID: note.id)
                            model.requestPin(kind: "note", id: note.id)
                        }.disabled(store.isReadOnly)
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Button {
                    if let note { model.manage(.notes, objectID: note.id) }
                    else if id == .translation {
                        model.translation.expand()
                        model.manage(.translation)
                    }
                    else if id == .planner { model.manage(.planner) }
                    else if id == .handoff { model.manage(.handoff) }
                    else if id == .transfers { model.manage(.devices, objectID: "active") }
                    else { model.manage(.activities) }
                    desktop.close(id)
                } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("在管理中心展开")
                Button { desktop.close(id) } label: { Image(systemName: "xmark.circle.fill") }
                    .help("收起，保留内容与任务")
            }.buttonStyle(.plain)
            if let note {
                NoteEditor(id: note.id, store: store, compact: true, copy: { model.copy($0) },
                           newNote: { desktop.newNote() })
            } else if id == .translation {
                TranslationView(model: model, surface: .panel)
            } else if id == .planner {
                DayMini(planner:model.planner)
            } else if id == .handoff {
                HandoffTray(center:model.handoff,compact:true)
            } else if id == .tasks {
                ActivityList(model: model, activities: model.activities)
            } else if id == .transfers {
                TransferStatusCard(size: .large, model: model, devices: model.devices)
            }
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .launcherPanel()
    }
}

struct DesktopOptions: View {
    let model: LauncherModel
    @ObservedObject var desktop: FloatingWindows
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                CompanionFace(headphones: false).frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("桌面小乐").font(.title2.bold())
                    Text("拖动靠边，双击打开开始屏幕").foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("显示小乐", isOn: Binding(get: { desktop.companionEnabled }, set: { desktop.setCompanion($0) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            Text("左键展开菜单，滚轮选择功能，右键打开悬浮窗。")
                .font(.callout).foregroundStyle(.secondary)
            Picker("快捷操作", selection: Binding(get: { desktop.horizontal }, set: {
                if $0 != desktop.horizontal { desktop.changeShape() }
            })) {
                Text("扇形").tag(false)
                Text("横条").tag(true)
            }.pickerStyle(.segmented)
            HStack {
                Button("展开小乐") { desktop.togglePalette() }
                Button(desktop.hidden.isEmpty ? "隐藏浮窗和小乐" : "恢复浮窗和小乐") { desktop.toggleHidden() }
            }
            Button("解除所有窗口穿透") { desktop.unlock() }
            Text("隐藏时保留语音面板。锁定穿透后，可从菜单栏恢复操作。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("新建悬浮便签", systemImage: "square.and.pencil") { desktop.newNote() }
                Button("悬浮传输") { desktop.show(.transfers) }
            }
            ForEach([FloatingID.music, .dictation], id: \.self) { id in
                HStack {
                    Button(id.title + "悬浮窗") { desktop.show(id) }
                    Spacer()
                    Button("贴到屏幕", systemImage: "pin") {
                        model.requestPin(kind: id.key, id: id == .music ? "player" : "voice")
                    }
                }
            }
            Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).frame(maxWidth: .infinity, alignment: .trailing)
        }.padding(23).frame(width: 440).launcherPresentation()
    }
}

struct DesktopButton: View {
    let model: LauncherModel
    @State private var showing = false
    var body: some View {
        Button("桌面与悬浮窗", systemImage: "macwindow.on.rectangle") { showing = true }
            .sheet(isPresented: $showing) { DesktopOptions(model: model, desktop: model.desktop) }
    }
}
