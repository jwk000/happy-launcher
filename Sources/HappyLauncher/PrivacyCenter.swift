import SwiftUI
import UniformTypeIdentifiers

extension LauncherModel {
    func exportWorkspace(privateBackup: Bool = false) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = privateBackup ? [BackupPanel.type] : [.json]
        panel.nameFieldStringValue = privateBackup ? "HappyLauncher-backup.hlbackup" : "HappyLauncher-layout.json"
        panel.message = privateBackup ? "下一步自动生成恢复码，也可自设密码。请将文件保存到本机以外的安全位置。" : "只包含各工作空间中卡片的类型、顺序和尺寸。"
        panel.begin { [self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if privateBackup {
                    guard !backingUp else { return }
                    guard !Privacy.privateMode else { throw WorkspaceError.message("隐私模式已禁止私人备份。") }
                    guard let password = BackupPanel.newBackupPassword(), !Privacy.privateMode else { return }
                    try goals.saveOpenDrafts()
                    store.cleanupClipboard()
                    guard store.flush(), let vault = store.vault else { throw WorkspaceError.message("保存失败，无法备份。") }
                    backingUp = true
                    notice = "正在加密备份…"
                    Task {
                        defer { backingUp = false }
                        do {
                            try await Task.detached(priority: .userInitiated) {
                                try PortableBackup.export(vault, to: url, password: password)
                            }.value
                            notice = "已生成密码备份，请分开保管备份文件和恢复码或密码。"
                        } catch { notice = error.localizedDescription }
                    }
                } else {
                    let bytes = try encoder.encode(SharedLayout(store.data, knownKinds: Set(registry.cards.keys)))
                    try PrivateFile.write(bytes, to: url)
                }
                if !privateBackup { notice = "已导出匿名布局。" }
            } catch { notice = error.localizedDescription }
        }
    }

    func stopCloudSpeech() {
        Privacy.cancel(.audio)
        if !dictation.localOnly && (dictation.active || dictation.canRetry) { dictation.cancel() }
        if !assistant.voice.localOnly && assistant.voice.active { assistant.voice.cancel() }
        if VoiceInput.shared.active && !VoiceInput.shared.session.localOnly { VoiceInput.shared.cancel() }
        planner.voice.cancelTranscription()
    }

    func setPrivacyMode(_ value: Bool) {
        VaultPreferences.current.set(value, forKey: Privacy.mode)
        clipboardMonitor.resetBaseline()
        guard value else { return }
        stopCloudSpeech()
        Privacy.cancel(.ai)
        Privacy.cancel(.translation)
        if !translation.runningOffline { translation.cancel() }
        translation.packages.cancel()
        sync.suspendNetworking()
    }
}

enum PrivacyTarget: String, CaseIterable {
    case mode = "隐私模式", clipboard = "剪贴板", speech = "语音与听写", network = "联网与设备", storage = "本地数据与导出"
}

struct PrivacyCenter: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var devices: DeviceController
    @VaultSetting(Privacy.mode) private var mode = false
    @VaultSetting(Privacy.denyAudio) private var denyAudio = false
    @VaultSetting(Privacy.denyAI) private var denyAI = false
    @VaultSetting(Privacy.disableCopy) private var disableCopy = false
    @VaultSetting(Privacy.cloudDictation) private var cloud = false
    @State private var showPolicy = false
    @State private var restore = false
    @State private var installed: Bool?
    @State private var backups = [URL]()
    @State private var removeBackup: URL?
    @State private var diskUsage = ""
    private var history: [ClipboardEntry] { store.data.clips.filter { !$0.retained } }

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                Section {
                    Toggle(isOn: Binding(get: { mode }, set: { model.setPrivacyMode($0) })) {
                        Label(mode ? "隐私模式已开启" : "隐私模式", systemImage: mode ? "shield.fill" : "shield")
                            .font(.headline).foregroundStyle(Color.launcherAccent)
                    }
                    Text("暂停自动采集、听写自动复制和粘贴，阻止在线翻译、翻译包下载、内置语音和 OpenAI 请求，断开设备同步。退出后需手动重开设备连接。已发送的数据无法撤回。")
                    Text("不限制脚本、插件、浏览器、飞书等外部工具，也不会隐藏已打开的窗口。").foregroundStyle(.secondary)
                }.id(PrivacyTarget.mode)
                clipboard.id(PrivacyTarget.clipboard)
                speech.id(PrivacyTarget.speech)
                network.id(PrivacyTarget.network)
                storage.id(PrivacyTarget.storage)
            }.formStyle(.grouped).toggleStyle(.switch)
            .onChange(of: model.privacyTarget, initial: true) { _, target in
                guard let target else { return }
                scroll.scrollTo(target, anchor: .top)
                model.privacyTarget = nil
            }
        }
        .task { refreshFiles(); installed = await LiveSpeechSupport.installed() }
        .sheet(isPresented: $showPolicy) { ClipboardPolicyView(store: store).launcherPresentation() }
    }

    private var clipboard: some View {
        Section("剪贴板") {
            ClipboardRecordingToggle(store: store)
            Text("始终过滤常见密钥、带标签的密码和验证码。规则可能漏判或误判，图片内的文字不会被检查。").foregroundStyle(.secondary)
            HStack {
                Text("近 24 小时 · \(history.count) 条，含 \(history.filter { $0.image != nil }.count) 张图片")
                Spacer()
                Button("图片、排除应用与数量…") { showPolicy = true }.disabled(store.isReadOnly)
                ClearClipboardHistory(store: store, afterClear: refreshFiles)
            }
        }
    }

    private var speech: some View {
        Section("语音与听写") {
            Toggle("禁止所有 Codex 语音上传", isOn: $denyAudio)
                .disabled(mode).onChange(of: denyAudio) { _, value in if value { model.stopCloudSpeech() } }
            Picker("全局语音转文字", selection: Binding(get: { cloud && !mode && !denyAudio }, set: { cloud = $0 })) {
                Text("仅本机普通话").tag(false)
                Text("Codex · 每次确认").tag(true)
            }.disabled(mode || denyAudio)
            Text(installed == true ? "本机普通话模型可用。本机识别失败不会自动上传。" :
                    installed == false ? "本机识别需要 macOS 26 和已安装的普通话模型。当前不可用，未启用联网回退。" : "检查本机模型中…")
                .foregroundStyle(.secondary)
            Toggle("转写后自动复制到系统剪贴板", isOn: Binding(get: { !mode && !disableCopy }, set: { disableCopy = !$0 }))
                .disabled(mode)
            DictationPasteControl(paste: model.dictation.autoPaste, requestPermission: model.projects.requestPermission)
                .disabled(mode || disableCopy)
        }
    }

    private var network: some View {
        Section("联网与设备") {
            Toggle("禁止小乐、知识库及智能调度访问 OpenAI", isOn: $denyAI)
                .disabled(mode).onChange(of: denyAI) { _, value in if value { Privacy.cancel(.ai) } }
            LabeledContent("chatgpt.com · 录音", value: mode || denyAudio ? "已禁止" : "逐次确认")
            LabeledContent("api.openai.com · 模型请求", value: mode || denyAI ? "已禁止" : "按功能授权")
            HStack {
                Text(devices.enabled ? "设备连接已开启 · 已连接 \(devices.connected.count) 台" : "局域网传输与中转已关闭")
                Spacer()
                if devices.enabled || devices.starting { Button("断开并关闭") { model.sync.suspendNetworking() } }
                Button("管理设备") { model.manage(.devices) }
            }
        }
    }

    private var storage: some View {
        Section("本地数据与导出") {
            HStack {
                Text(store.vault == nil ? "数据库不可用" : "加密数据库 · \(diskUsage) · AES-256-GCM")
                Spacer()
                Button("打开目录") { NSWorkspace.shared.open(model.dataDirectory) }
                Button("刷新") { refreshFiles() }
            }
            if let vault = store.vault {
                Label(vault.autoUnlockReady ? "本机已启用安全隔区自动解锁" : "本机使用系统钥匙串解锁",
                      systemImage: "lock.open").foregroundStyle(.secondary)
            }
            Text("匿名布局仅含卡片类型、顺序和尺寸。密码备份包含加密数据库中的全部记录，恢复时需要对应的恢复码或自设密码。").foregroundStyle(.secondary)
            HStack {
                Button("导出匿名布局…") { model.exportWorkspace() }
                Button(model.backingUp ? "正在备份…" : "创建密码备份…") { model.exportWorkspace(privateBackup: true) }.disabled(mode || store.isReadOnly || model.backingUp)
                Button("从密码备份恢复…") { restore = true }.disabled(model.backingUp)
                    .confirmationDialog("重启后选择备份文件并输入恢复码或密码。恢复会替换本机数据，建议先备份当前数据库。", isPresented: $restore, titleVisibility: .visible) {
                        Button("重启并选择备份…") { BackupPanel.restart() }
                    }
            }
            Text("请将恢复码或密码与 .hlbackup 文件分开保管。已导出的文件不会自动清理，恢复时会移除满 24 小时的剪贴板历史。旧版 .sqlite 副本仍需原钥匙串。").font(.callout).foregroundStyle(.secondary)
            if !backups.isEmpty {
                Text("删除后无法用该文件恢复旧版本。").foregroundStyle(.secondary)
                ForEach(backups, id: \.self) { file in
                    HStack {
                        Text(file.lastPathComponent).font(.callout.monospaced())
                        Spacer()
                        Button("删除…", role: .destructive) { removeBackup = file }.disabled(store.isReadOnly)
                    }
                }
                .confirmationDialog("永久删除 \(removeBackup?.lastPathComponent ?? "")？", isPresented: Binding(get: { removeBackup != nil }, set: { if !$0 { removeBackup = nil } }), titleVisibility: .visible, presenting: removeBackup) { file in
                    Button("永久删除", role: .destructive) {
                        do {
                            try VaultRecord(file).remove()
                            refreshFiles()
                        } catch { model.notice = error.localizedDescription }
                    }
                }
            }
        }
    }

    private func refreshFiles() {
        let db = model.dataDirectory.appendingPathComponent(EncryptedVault.filename)
        let bytes = (try? db.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        diskUsage = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        backups = (1..<WorkspaceData.currentVersion).map { model.dataDirectory.appendingPathComponent("workspace-v\($0)-backup.json") }
            .filter { store.vault != nil && VaultRecord($0).exists() }
    }
}
