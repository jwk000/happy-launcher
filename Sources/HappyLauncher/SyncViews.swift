import SwiftUI

struct SyncManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var sync: SyncController
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var devices: DeviceController
    @State private var token = ""
    @State private var review: SyncPending?
    @State private var resolving: SyncResolution?
    @State private var clearing = false
    @State private var removing = false
    private let tabs = ["范围", "连接", "本机路径", "待审核", "冲突", "变更记录"]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("同步方案", selection: Binding(get: { sync.selection ?? "" }, set: { sync.selection = $0 })) {
                    Text("选择同步设备").tag("")
                    ForEach(sync.profiles) { profile in Text(name(profile.id)).tag(profile.id) }
                }.frame(maxWidth: 330)
                Menu("添加设备") {
                    ForEach(devices.devices.filter(\.trusted)) { device in Button(device.name) { sync.addProfile(device.id) } }
                }.disabled(devices.devices.filter(\.trusted).isEmpty)
                Spacer()
                if let profile = sync.selected {
                    Button(profile.paused ? "启用同步" : "暂停同步") { sync.pause(profile.id, !profile.paused) }
                    Button(sync.availability == .ready ? "立即对账" : profile.waiting ? "已排队" : "排队对账") { sync.synchronize(profile.id) }
                        .disabled(profile.paused || sync.busy.contains(profile.id) || (sync.availability != .ready && profile.waiting))
                    if sync.canCancel(profile.id) { Button("取消") { sync.cancel(profile.id) } }
                    ScreenPin(model, "sync", profile.id)
                }
            }
            if let profile = sync.selected {
                HStack {
                    SyncRecoveryStatus(sync: sync, peer: profile.id)
                    if let date = profile.lastExchange { Text("最近交换：" + date.formatted(date: .abbreviated, time: .shortened)) }
                    Text("待审核 \(sync.state.pending.filter { $0.peer == profile.id }.count) · 冲突 \(sync.conflictCount(profile.id))")
                }.font(.caption).foregroundStyle(.secondary)
                SyncProgressView(devices: devices, profile: profile, compact: false)
            }
            Picker("同步详情", selection: $sync.page) { ForEach(tabs, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch sync.page {
                    case "范围": scope
                    case "连接": connection
                    case "本机路径": bindings
                    case "待审核": pending
                    case "冲突": conflicts
                    default: histories
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            Text(sync.notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .sheet(item: $resolving) { item in SyncConflictSheet(item: item, sync: sync).launcherPresentation() }
        .confirmationDialog("应用这个批次的配置？", isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }), titleVisibility: .visible) {
            Button("应用无冲突变更，保留冲突版本") {
                if let review { do { try sync.review(review) } catch { sync.notice = error.localizedDescription } }
                review = nil
            }
        } message: { Text("会重新检查当前本机修订；并发修改保留在冲突页。命令不会自动执行，本机路径需要重新绑定。") }
        .confirmationDialog("清空同步历史记录？", isPresented: $clearing, titleVisibility: .visible) {
            Button("仅清空历史", role: .destructive) { store.update { $0.syncState?.history.removeAll() } }
        } message: { Text("不会删除配置、待审核批次、冲突或墓碑。") }
        .confirmationDialog("移除此同步方案？", isPresented: $removing, titleVisibility: .visible) {
            Button("移出同步集合", role: .destructive) { if let profile = sync.selected { sync.removeProfile(profile.id) } }
        } message: { Text("停止同步并断开该设备；保留本机配置、修订和配对。") }
    }
    private func name(_ id: String) -> String { devices.devices.first { $0.id == id }?.name ?? String(id.prefix(12)) }
    @ViewBuilder private var scope: some View {
        if let profile = sync.selected {
            Text("发送范围 · \(profile.keys.count) 个对象").font(.headline)
            Text("仅发送勾选对象及其修订历史。新建对象不会自动加入；删除已选对象会同步删除标记。脚本正文与网址可能包含敏感信息，请检查后选择。临时便签默认不勾选，剪贴板只列出保留的文字片段。")
                .font(.caption).foregroundStyle(.secondary)
            let objects = SyncCodec.objects(store.data)
            ForEach(SyncKind.allCases, id: \.self) { kind in
                DisclosureGroup(kind.title) {
                    let keys = Set(objects.keys.filter { $0.hasPrefix(kind.rawValue + ":") }).union(profile.keys.filter { $0.hasPrefix(kind.rawValue + ":") }).sorted()
                    HStack {
                        Button("选择当前全部") { sync.editProfile(profile.id) { $0.keys.formUnion(keys) } }
                        Button("取消本类") { sync.editProfile(profile.id) { $0.keys.subtract(keys) } }
                    }.controlSize(.small)
                    ForEach(keys, id: \.self) { key in
                        Toggle(SyncCodec.title(key: key, data: objects[key]), isOn: Binding(get: { profile.keys.contains(key) }, set: { enabled in
                            sync.editProfile(profile.id) { if enabled { $0.keys.insert(key) } else { $0.keys.remove(key) } }
                        }))
                    }
                    if keys.isEmpty { Text("暂无可同步对象").foregroundStyle(.secondary) }
                }
            }
            let missing = sync.missingDependencies(profile)
            if !missing.isEmpty {
                Text("布局缺少 \(missing.count) 个依赖，补齐前不能发送：" + missing.sorted().joined(separator: "、")).foregroundStyle(.orange).font(.caption)
                Button("将卡片依赖加入范围") { sync.includeDependencies(profile.id) }
            }
            Divider()
            Text("允许从此设备接收的类型").font(.headline)
            Text("接收后先保存到待审核列表，明确应用后才修改本机。两端分别设置，不随配置同步。") .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170))], alignment: .leading) {
                ForEach(SyncKind.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: Binding(get: { profile.receiveKinds.contains(kind.rawValue) }, set: { enabled in
                        sync.editProfile(profile.id) { if enabled { $0.receiveKinds.insert(kind.rawValue) } else { $0.receiveKinds.remove(kind.rawValue) } }
                    }))
                }
            }
            Text("不发送：自动剪贴历史、日志、运行输入、环境变量、文件正文、本机路径与书签、窗口会话、设备私钥和配对信任、执行授权、页面状态。") .font(.caption).foregroundStyle(.secondary)
            Button("移除此同步方案…", role: .destructive) { removing = true }
        } else { ContentUnavailableView("选择配对设备创建同步方案", systemImage: "arrow.triangle.2.circlepath", description: Text("先在附近设备完成双方身份确认，再分别选择同步范围。")) }
    }
    @ViewBuilder private var connection: some View {
        if let profile = sync.selected {
            Text("优先使用已验证的局域网连接").font(.headline)
            Button("连接设备") { if let device = devices.devices.first(where: { $0.id == profile.id }) { devices.connectDevice(device) } }.disabled(!devices.enabled)
            Divider()
            Text("公网内存中转").font(.headline)
            Text("双方需同时在线，并在同一中转地址开启连接。服务器只转发设备间 TLS 密文，断开即清除会话，不提供离线缓存。首次设备配对仍在局域网完成。")
            VoiceTextField("tls://服务器:端口", text: Binding(get: { profile.relayURL }, set: { value in sync.editProfile(profile.id) { $0.relayURL = value } })).textFieldStyle(.roundedBorder)
            VoiceTextField("固定服务器证书 SHA-256（公共 CA 证书可留空）", text: Binding(get: { profile.relayFingerprint }, set: { value in sync.editProfile(profile.id) { $0.relayFingerprint = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } })).textFieldStyle(.roundedBorder)
            SecureField("中转令牌（保存到钥匙串，已有令牌可留空）", text: $token).textFieldStyle(.roundedBorder)
            HStack {
                Button("开启中转连接") { sync.connectRelay(token: token); token = "" }.disabled(!devices.enabled || profile.paused)
                Button("断开并停止重试") { sync.cancel(profile.id) }
                Button("导入中转连接配置…") { importRelay(profile.id) }
            }
            Toggle("自动重连中转，继续已接受的文件传输和未完成的对账", isOn: Binding(get: { profile.automaticRecovery != false }, set: { sync.setAutomaticRecovery(profile.id, enabled: $0) }))
            Text("两端都开启时，中转到期会自动重连，核对进度后继续本次传输。手动暂停、取消或重启应用会停止文件自动续传。唤醒或切网后等网络稳定再恢复连接，连续失败时等待 2–60 秒再试。")
                .font(.caption).foregroundStyle(.secondary)
            SyncRecoveryStatus(sync: sync, peer: profile.id)
            if sync.canRetryNow(profile.id) {
                Button("立即重试") { sync.retryNow(profile.id) }.disabled(profile.paused || !devices.enabled)
            }
        }
    }
    private var pending: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sync.state.pending.filter { sync.selection == nil || $0.peer == sync.selection }) { item in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(name(item.peer) + " · " + item.date.formatted()).font(.headline)
                        let revisions = Dictionary(uniqueKeysWithValues: item.batch.revisions.map { ($0.id, $0) })
                        ForEach(Set(item.batch.revisions.map(\.key)).sorted(), id: \.self) { key in
                            DisclosureGroup(SyncCodec.title(key: key, data: SyncCodec.heads(revisions, key: key).first?.payload)) {
                                ForEach(SyncCodec.heads(revisions, key: key)) { revision in
                                    Text(SyncCodec.preview(revision)).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                        }
                        HStack { Button("审核并应用…") { review = item }; Button("忽略本次") { sync.reject(item) } }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }
            }
            if sync.state.pending.isEmpty { Text("暂无待审核变更").foregroundStyle(.secondary) }
        }
    }
    private var conflicts: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sync.conflicts.keys.sorted(), id: \.self) { key in
                let heads = sync.conflicts[key]!
                HStack {
                    VStack(alignment: .leading) { Text(SyncCodec.title(key: key, data: heads.first?.payload)); Text("\(heads.count) 个并发版本 · 包含删除：\(heads.contains { $0.payload == nil } ? "是" : "否")").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Button("比较与处理…") { resolving = SyncResolution(key: key, revisions: heads) }
                }
            }
            ForEach(sync.state.revisions.values.filter { $0.schema != 1 || $0.kind == nil }.sorted { $0.id < $1.id }) { value in
                Text("需升级 · " + value.key + " · 原始修订已保留").foregroundStyle(.orange)
            }
            ForEach(sync.state.revisions.values.filter { value in
                value.kind != nil && value.schema == 1 && sync.state.applied[value.key] != value.id &&
                SyncCodec.heads(sync.state.revisions, key: value.key).map(\.id) == [value.id]
            }.sorted { $0.key < $1.key }) { value in
                HStack {
                    Text("等待依赖 · " + SyncCodec.title(key: value.key, data: value.payload))
                    Button("重新检查并应用") { do { try sync.applyDeferred(value) } catch { sync.notice = error.localizedDescription } }
                }
            }
            if sync.conflicts.isEmpty { Text("没有并发冲突。处理冲突不会按设备时间自动覆盖，原始修订始终保留。").foregroundStyle(.secondary) }
        }
    }
    private var histories: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("最近 200 条同步历史").font(.headline); Spacer(); Button("清空历史…") { clearing = true } }
            ForEach(sync.state.history.filter { sync.selection == nil || $0.peer == sync.selection || $0.peer == "本机" }) { entry in
                GroupBox { VStack(alignment: .leading, spacing: 5) {
                    Text(entry.result + " · " + name(entry.peer)).fontWeight(.medium)
                    Text(entry.detail).textSelection(.enabled)
                    Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(5) }
            }
        }
    }
    private var bindings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("路径绑定仅在这台电脑生效，不会发送到其他设备。").foregroundStyle(.secondary)
            ForEach(store.data.favorites.filter { !$0.isWeb }) { value in
                bindingRow(value.title, value.location) { model.manage(.files, objectID: value.id) }
            }
            ForEach(store.data.projects ?? []) { value in bindingRow(value.title, value.resource?.location ?? "") { model.manage(.projects, objectID: value.id) } }
            ForEach(store.data.repositories ?? []) { value in bindingRow(value.title, value.resource.location) { model.manage(.git, objectID: value.id) } }
            ForEach(store.data.comparisonPresets ?? []) { value in bindingRow(value.title, value.left.location + " ↔ " + value.right.location) { model.comparisonID = value.id; model.filesPage = .presets; model.manage(.files) } }
            ForEach(store.data.syncedCommands ?? []) { command in
                HStack {
                    VStack(alignment: .leading) { Text(command.name); Text(command.workingDirectory ?? "未绑定工作目录").font(.caption).foregroundStyle(.secondary) }
                    Spacer(); Button("绑定工作目录…") { bindCommand(command.id) }
                    Button("查看命令") { model.manage(.commands, objectID: command.id) }
                }
            }
        }
    }
    private func bindingRow(_ title: String, _ path: String, action: @escaping () -> Void) -> some View {
        HStack { VStack(alignment: .leading) { Text(title); Text(path.isEmpty ? "需要绑定本机路径" : path).font(.caption).foregroundStyle(path.isEmpty ? .orange : .secondary) }; Spacer(); Button("定位 / 重新绑定…", action: action) }
    }
    private func importRelay(_ peer: String) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let bytes = try Data(contentsOf: url)
                guard bytes.count <= 8192, let config = try JSONSerialization.jsonObject(with: bytes) as? [String: String],
                      let endpoint = config["url"], let pin = config["fingerprint"], let secret = config["token"],
                      let target = URL(string: endpoint), target.scheme == "tls", target.host != nil, target.port != nil,
                      pin.count == 64, pin.allSatisfy({ $0.isHexDigit }) else { throw LANError.message("中转连接配置无效。") }
                let account = SyncCodec.hash(Data((devices.dataDirectory.path + endpoint).utf8))
                _ = try RelayCredential.readOrSave(secret, account: account)
                sync.editProfile(peer) { $0.relayURL = endpoint; $0.relayFingerprint = pin }
                sync.notice = "已导入中转地址与证书指纹；令牌保存在本机钥匙串。连接配置文件含令牌，请妥善保管。"
            } catch { sync.notice = error.localizedDescription }
        }
    }
    private func bindCommand(_ id: String) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let path = panel.url?.path else { return }
            store.update { data in if let i = data.syncedCommands?.firstIndex(where: { $0.id == id }) { data.syncedCommands?[i].workingDirectory = path } }
        }
    }
}
struct SyncResolution: Identifiable { var id: String { key }; let key: String; let revisions: [SyncRevision] }
struct SyncConflictSheet: View {
    let item: SyncResolution
    @ObservedObject var sync: SyncController
    @Environment(\.dismiss) private var dismiss
    @State private var chosen = ""
    @State private var text = ""
    @State private var merge = false
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("处理对象冲突").font(.title2.bold())
            Text(item.key).font(.caption).textSelection(.enabled)
            ScrollView {
                ForEach(item.revisions) { revision in
                    GroupBox {
                        VStack(alignment: .leading) {
                            HStack {
                                Button(chosen == revision.id ? "已选择此版本" : revision.payload == nil ? "选择删除" : "选择此版本") {
                                    chosen = revision.id
                                    if let data = revision.payload, let note = try? JSONDecoder().decode(NoteDocument.self, from: data) { text = note.text }
                                }
                                Text("作者 " + String(revision.author.prefix(12))).font(.caption)
                            }
                            Text(SyncCodec.preview(revision)).font(.caption.monospaced()).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if item.key.hasPrefix("note:"), item.revisions.first(where: { $0.id == chosen })?.payload != nil {
                Toggle("手动合并便签正文", isOn: $merge)
                if merge { VoiceTextEditor(text: $text).font(.body.monospaced()).frame(minHeight: 120).padding(6).launcherCard(radius: 8) }
            }
            Text(error).foregroundStyle(.red)
            HStack {
                Button("稍后处理") { dismiss() }; Spacer()
                Button("确认选择并保留原始修订") {
                    do { try sync.resolve(key: item.key, choosing: chosen, mergedText: merge ? text : nil, expectedHeads: Set(item.revisions.map(\.id))); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.disabled(chosen.isEmpty)
            }
        }.padding(24).frame(width: 740, height: 620)
    }
}
private struct SyncProgressView: View {
    @ObservedObject var devices: DeviceController
    let profile: SyncProfile
    let compact: Bool

    private var records: [SyncTransferProgress] {
        let both = [devices.syncProgress[profile.id], devices.syncReceiving[profile.id]].compactMap { $0 }
        let pending = both.filter { !$0.complete }
        if compact { return Array((pending.isEmpty ? both.filter { $0.resumedAt > 0 } : pending).prefix(1)) }
        return both.filter { !$0.complete || $0.resumedAt > 0 }
    }

    var body: some View {
        ForEach(records, id: \.outgoing) { item in
            let direction = item.outgoing ? "发送" : "接收"
            let phase = item.complete ? "已确认" : profile.paused ? "已暂停" :
                !devices.connected.contains(profile.id) ? "待续传" : item.resumedAt > 0 ? "续传中" : "传输中"
            let skipped = item.resumedAt > 0 ? " · 已跳过 " + bytes(item.resumedAt) : ""
            VStack(alignment: .leading, spacing: 2) {
                Text(direction + " · " + phase + " " + String(Int(item.fraction * 100)) + "%" +
                     (compact ? "" : " · " + bytes(item.confirmed) + " / " + bytes(item.total)) + skipped)
                    .font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                if !item.complete { ProgressView(value: item.fraction) }
            }
        }
    }
    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
}

struct SyncStatusCard: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var sync: SyncController
    @ObservedObject var store: WorkspaceStore
    var body: some View {
        if let profile = sync.profiles.first(where: { $0.id == card.sourceID }) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(model.devices.devices.first { $0.id == profile.id }?.name ?? "配对设备").font(.caption).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("待审核 \(sync.state.pending.filter { $0.peer == profile.id }.count) · 冲突 \(sync.conflictCount(profile.id))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                SyncRecoveryStatus(sync: sync, peer: profile.id)
                SyncProgressView(devices: model.devices, profile: profile, compact: card.size == .medium)
                if card.size.showsDetails, let date = profile.lastExchange { Text("最近交换：" + date.formatted()).font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                HStack {
                    let retrying = sync.canRetryNow(profile.id)
                    let queued = sync.availability != .ready && profile.waiting && !profile.paused
                    Button(profile.paused ? "恢复" : retrying ? "重试" : queued ? "已排队" : sync.availability == .ready ? "对账" : "排队对账") {
                        if profile.paused { sync.pause(profile.id, false) }
                        else if retrying { sync.retryNow(profile.id) }
                        else { sync.synchronize(profile.id) }
                    }.disabled(sync.busy.contains(profile.id) || queued)
                    if sync.busy.contains(profile.id) {
                        Button("暂停") { sync.pause(profile.id, true) }
                        Button("取消") { sync.cancel(profile.id) }
                    }
                    Menu {
                        if sync.canRetryNow(profile.id) {
                            Button("立即重试") { sync.retryNow(profile.id) }
                        }
                        Button("范围与连接…") { model.manage(card) }
                        Button("审核与冲突…") { model.manage(card); sync.page = sync.conflicts.isEmpty ? "待审核" : "冲突" }
                        Button(profile.paused ? "恢复同步" : "暂停同步") { sync.pause(profile.id, !profile.paused) }
                        if sync.canCancel(profile.id) { Button("取消") { sync.cancel(profile.id) } }
                    } label: { Image(systemName: "ellipsis") }.frame(width: 24)
                }.controlSize(.small)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else { Text("同步方案已移除").foregroundStyle(.secondary); Button("配置同步…") { model.devices.page = "配置同步"; model.manage(.devices) } }
    }
}

struct SyncRecoveryStatus: View {
    @ObservedObject var sync: SyncController
    let peer: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(sync.status(peer)).font(.caption).lineLimit(2).help(sync.status(peer))
            if let date = sync.recovery[peer]?.nextAttempt, sync.canRetryNow(peer) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("\(max(0, Int(ceil(date.timeIntervalSince(context.date))))) 秒后重试")
                        .font(.caption.monospacedDigit()).foregroundStyle(.orange)
                }
            }
        }.accessibilityElement(children: .combine)
    }
}
