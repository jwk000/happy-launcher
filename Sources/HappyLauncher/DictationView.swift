import SwiftUI

struct DictationManagementView: View {
    let model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                ToolNavigation(model: model, family: .voice)
                Spacer()
                Button("悬浮", systemImage: "pip.enter") { model.presentDictation?() }
                ScreenPin(model, "dictation", "voice")
            }
            HStack {
                Button("保存转写记录") {
                    guard !model.dictation.text.isEmpty else { model.notice = "请先完成转写。"; return }
                    model.planner.voice.importText(model.dictation.text)
                    model.manage(.journal)
                }
                Button("加入接力盘",systemImage:"tray.and.arrow.down") {
                    model.handoff.addText(model.dictation.text,source:"语音转写")
                }
                Spacer()
                Text("录音时切换到其他应用，浮窗会继续显示进度。").font(.callout).foregroundStyle(.secondary)
            }
            DictationView(session: model.dictation, hotKey: model.hotKey, saveNote: model.store.isReadOnly ? nil : { model.saveDictationNote() })
                .launcherCard(radius: 12)
            VStack(spacing: 12) {
                DictationShortcutControl(hotKey: model.hotKey)
            }.padding(18).launcherCard(radius: 12)
            HStack {
                Label("默认本机普通话，最长 5 分钟。联网模式每次上传前都需确认。", systemImage: "info.circle")
                Button("识别与自动粘贴设置…") { model.openPrivacy(.speech) }
            }
                .font(.callout).foregroundStyle(.secondary)
        }.padding(24)
    }
}

struct DictationPasteControl: View {
    @ObservedObject var paste: DictationPaste
    let requestPermission: () -> Void
    @State private var trusted = AXIsProcessTrusted()

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Label("转写完成后自动粘贴", systemImage: "doc.on.clipboard").font(.headline)
                Text(!Privacy.autoCopy ? "自动复制已暂停，转写结果仅显示在窗口内。" : paste.enabled && !trusted
                     ? "需要辅助功能权限。授权前只复制，可按 ⌘V 粘贴。"
                     : paste.enabled ? "录音前后的输入框相同时自动粘贴，切换后只复制。" : "转写后只复制，按 ⌘V 粘贴。")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if Privacy.autoCopy && paste.enabled && !trusted { Button("授权辅助功能…", action: requestPermission) }
            Toggle("转写完成后自动粘贴", isOn: Binding(get: { Privacy.autoCopy && paste.enabled }, set: { paste.enabled = $0 })).disabled(!Privacy.autoCopy).labelsHidden().toggleStyle(.switch)
        }
        .onAppear { trusted = AXIsProcessTrusted() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            trusted = AXIsProcessTrusted()
        }
    }
}

struct DictationView: View {
    @ObservedObject var session: Dictation
    @ObservedObject var hotKey: GlobalHotKey
    var close: (() -> Void)?
    var saveNote: (() -> Void)?

    private func transcript(_ text: String, live: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text)
                    .font(.system(size: 17)).lineSpacing(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: text, initial: true) { _, _ in
                if live { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .padding(12)
        .launcherCard(radius: 10)
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 12) {
                switch session.phase {
                case .ready:
                    Image(systemName: "waveform.and.mic").font(.system(size: 32)).foregroundStyle(Color.launcherAccent)
                    if close == nil {
                        Text(session.localSession ? "本机普通话识别，录音不上传" : "联网转写，停止后需确认上传").foregroundStyle(.secondary)
                        Button("开始录音", systemImage: "mic.fill", action: session.toggle)
                            .buttonStyle(LauncherActionStyle()).controlSize(.large).padding(.top, 6)
                    } else {
                        Text(session.localSession ? "本机普通话识别" : "联网转写，停止后需确认上传")
                    }
                case .authorizing:
                    ProgressView().controlSize(.small)
                    Text("请允许 HappyLauncher 使用麦克风")
                case .recording:
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text("正在录音")
                        Text(String(format: "%02d:%02d", session.seconds / 60, session.seconds % 60))
                            .monospacedDigit().fontWeight(.medium)
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(0..<20, id: \.self) { i in
                                Capsule().fill(Float(i) < session.level * 20 ? Color.launcherAccent : Color.secondary.opacity(0.18))
                                    .frame(width: 4, height: 14)
                            }
                        }.accessibilityLabel("麦克风音量")
                    }.font(.headline)
                    if session.draft.isEmpty {
                        Text(session.previewAvailable ? "请说话，文字会显示在这里…" : "本机暂时无法实时预览")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .launcherCard(radius: 10)
                    } else {
                        transcript(session.draft, live: true)
                    }
                case .awaitingUpload:
                    Label("将这次录音发送给 Codex 转写？", systemImage: "icloud.and.arrow.up").font(.headline)
                    Text("完整录音（约 \(session.seconds) 秒）将发送至 chatgpt.com。取消会丢弃录音。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if !session.draft.isEmpty { transcript(session.draft, live: false) }
                case .transcribing:
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(session.localOnly ? "本机识别中…" : "Codex 正在转写…")
                    }
                    if !session.draft.isEmpty { transcript(session.draft, live: true) }
                case .denied:
                    Label("没有麦克风权限", systemImage: "mic.slash")
                    Button("打开系统设置，允许访问麦克风") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                    }.buttonStyle(.link)
                case .failed(let message):
                    Label("未能完成转写", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message).multilineTextAlignment(.center).lineLimit(3).help(message)
                    if !session.draft.isEmpty { transcript(session.draft, live: true) }
                case .finished:
                    transcript(session.text, live: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if session.phase != .ready || close != nil {
                status
                actions
            }
        }
        .padding(20)
    }

    private var status: some View {
        HStack {
            if session.phase == .finished {
                let copied = session.copied && session.pasteOutcome != .clipboardChanged
                Label(session.copied ? session.pasteOutcome.message : "请手动复制", systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                    .foregroundStyle(copied ? Color.green : Color.secondary)
            } else if session.copied {
                Label("已复制本机草稿", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else if session.canRetry {
                Text(close == nil ? "可重试本次录音，清除后丢弃" : "可重试本次录音，关闭后丢弃").foregroundStyle(.secondary)
            } else {
                Text(session.localSession ? "本机识别 · 不上传" : session.phase == .awaitingUpload ? "尚未上传" : "联网转写 · 逐次确认").foregroundStyle(.secondary)
            }
            Spacer()
            if close != nil && hotKey.dictationActive {
                Text(hotKey.dictationChoice.title).fontWeight(.medium)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            }
        }.font(.callout)
    }

    private var actions: some View {
        HStack {
            let recording = session.phase == .recording || session.phase == .authorizing
            if let close {
                Button(recording || session.phase == .awaitingUpload ? "取消录音" : "关闭", action: close).keyboardShortcut(.cancelAction)
            } else if session.phase != .ready {
                Button(recording || session.phase == .awaitingUpload ? "取消录音" : session.phase == .transcribing ? "取消转写" : "清除", action: session.cancel)
            }
            Spacer()
            if session.phase == .finished, let saveNote {
                Button("存为便签", systemImage: "note.text.badge.plus", action: saveNote)
            }
            if session.phase == .finished { Button("再次复制", action: session.copy) }
            if case .failed = session.phase, !session.draft.isEmpty {
                Button("复制草稿", action: session.copy)
            }
            if session.canRetry { Button("重试转写", action: session.retry) }
            if session.phase == .awaitingUpload {
                Button("确认上传本次录音", action: session.confirmUpload).buttonStyle(.borderedProminent)
            } else if session.phase == .recording {
                Button(action: session.toggle) { Label("停止并转写", systemImage: "stop.fill") }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else if session.phase != .authorizing && session.phase != .transcribing {
                Button(action: session.toggle) {
                    Label(session.phase == .finished || session.canRetry ? "重新录音" : "开始录音", systemImage: "mic.fill")
                }.buttonStyle(LauncherActionStyle())
            }
        }.controlSize(.large)
    }
}
