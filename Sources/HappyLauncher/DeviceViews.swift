import SwiftUI

struct DevicesManagementView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var devices: DeviceController
    @State private var manual = false
    @State private var host = ""
    @State private var port = "53319"
    @State private var query = ""
    @State private var historyType = "传输记录"
    @State private var historyDevice = ""
    @State private var historyState = "全部"
    @State private var historyDirection = "全部"
    @State private var historyDays = 0
    @State private var clearing = false
    @State private var clearIDs: Set<String> = []
    @State private var clearConnections = false
    @State private var revoke: LANDevice?
    private let pages = ["附近设备", "已配对设备", "传输任务", "收件箱", "历史记录", "配置同步"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                LauncherHeading(title: "设备与同步", icon: "network")
                Text("设备传送与配置同步").foregroundStyle(.secondary)
                Spacer()
                Button(devices.enabled ? "关闭局域网" : devices.starting ? "正在开启…" : "开启局域网") {
                    if devices.enabled { devices.stop() }
                    else { Task { do { try await devices.start() } catch { devices.notice = error.localizedDescription } } }
                }.disabled(devices.starting || devices.hasActiveTransfers || devices.hasActiveSync || store.isReadOnly)
                Button("手动连接…") { manual = true }.disabled(!devices.enabled)
            }
            HStack {
                Picker("页面", selection: $devices.page) { ForEach(pages, id: \.self) { Text($0).tag($0) } }.pickerStyle(.segmented)
                Button("刷新发现") { devices.refreshDiscovery() }.disabled(!devices.enabled)
            }
            if !devices.pairRequests.isEmpty { pairingRequests }
            Group {
                switch devices.page {
                case "配置同步": SyncManagementView(model: model, sync: model.sync, store: store, devices: devices)
                case "附近设备": discovery
                case "已配对设备": pairedDevices
                case "传输任务": transfers
                case "收件箱": inbox
                default: histories
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Text(devices.notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(3)
        }.padding(24)
        .sheet(isPresented: $manual) { manualConnection.launcherPresentation() }
        .sheet(isPresented: Binding(get: { devices.composerDeviceID != nil }, set: { if !$0 { devices.composerDeviceID = nil } })) {
            LANSendSheet(devices: devices).launcherPresentation()
        }
        .confirmationDialog("清空当前范围的 \(clearIDs.count) 条记录？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空这些记录", role: .destructive) {
                store.update { data in
                    if clearConnections { data.connectionHistory?.removeAll { clearIDs.contains($0.id) } }
                    else { data.transferHistory?.removeAll { clearIDs.contains($0.id) && !$0.activeOrResumable } }
                }
            }
        } message: { Text("保留待续传任务、配对和已接收的文件。") }
        .confirmationDialog("解除设备配对？", isPresented: Binding(get: { revoke != nil }, set: { if !$0 { revoke = nil } }), titleVisibility: .visible) {
            Button("解除配对", role: .destructive) { if let value = revoke { devices.unpair(value.id) }; revoke = nil }
        } message: { Text("将断开连接并取消该设备未完成的任务。已有文件保留，设备卡片显示需重新配对。") }
    }
    private var pairingRequests: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(devices.pairRequests) { request in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("与 \(request.name) 配对").font(.headline)
                                Spacer()
                                Text(request.expires, style: .timer).monospacedDigit()
                            }
                            Text(request.code).font(.title.monospaced().bold()).textSelection(.enabled)
                            Text("请在另一台电脑的 HappyLauncher 上核对相同校验码，再分别确认。设备名和广播地址不能作为身份依据。")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("身份：\(request.fingerprint)").font(.caption2.monospaced()).textSelection(.enabled)
                            HStack {
                                Button(request.accepted ? "已确认，等待对方" : "两端校验码相同，确认配对") { devices.confirmPair(request, accept: true) }.disabled(request.accepted)
                                Button("拒绝") { devices.confirmPair(request, accept: false) }
                            }
                        }.padding(4)
                    }
                }
            }
        }.frame(maxHeight: 240)
    }
    private var discovery: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                GroupBox("本机与连接") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            VoiceTextField("本机名称", text: Binding(get: { devices.settings.name }, set: { name in updateSettings { $0.name = String(name.prefix(80)) } }))
                                .textFieldStyle(.roundedBorder).frame(maxWidth: 300).disabled(devices.enabled)
                            VoiceTextField("监听端口", text: Binding(get: { String(devices.settings.port) }, set: { value in
                                if let number = UInt16(value), number > 0 { updateSettings { $0.port = number } }
                            })).textFieldStyle(.roundedBorder).frame(width: 100).disabled(devices.enabled)
                            Text(devices.enabled ? "已开启 · 端口 \(String(devices.listenPort))" : "关闭 · 不公告、不监听").foregroundStyle(.secondary)
                        }
                        if devices.enabled { Text("本机地址：" + (devices.localAddresses.isEmpty ? "未找到活动 IPv4 地址，可使用本机主机名" : devices.localAddresses.joined(separator: " · "))).font(.caption.monospaced()).textSelection(.enabled) }
                        HStack {
                            Button(devices.pairingOpen ? "重新开放配对 5 分钟" : "允许新设备配对 5 分钟") { devices.beginPairing() }.disabled(!devices.enabled)
                            if let expiry = devices.pairingUntil {
                                Text("配对窗口剩余").font(.caption); Text(expiry, style: .timer).font(.caption.monospacedDigit())
                                Button("停止新配对") { devices.endPairing() }
                            }
                        }
                        Text("双方开启局域网后，在接收端允许配对，再从附近列表或手动地址连接。每次接收文件都需要确认；配置同步请在独立子页设置范围；LocalSend 互操作尚未接入。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Text("默认接收位置：\(devices.receiveDirectory.path)").font(.caption).textSelection(.enabled)
                            Button("选择目录…") { chooseReceiveDirectory() }
                        }
                        if !devices.localID.isEmpty { Text("本机身份：\(devices.localID)").font(.caption2.monospaced()).textSelection(.enabled) }
                        Button("打开系统局域网权限设置") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                        }
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                }
                ListFilter("搜索附近设备", text: $query)
                ForEach(devices.nearby.filter { query.isEmpty || $0.name.localizedStandardContains(query) }) { peer in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(peer.name, systemImage: "desktopcomputer")
                            Text(peer.compatible ? "HappyLauncher v1 · macOS · 局域网公告，连接后验证身份" : "协议版本不兼容")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let device = devices.devices.first(where: { $0.id == peer.id && $0.trusted }) {
                            Button(devices.connected.contains(peer.id) ? "查看设备" : "连接") {
                                devices.selection = peer.id; devices.page = "已配对设备"
                                if !devices.connected.contains(peer.id) { devices.connectDevice(device) }
                            }
                        } else {
                            Button("连接并配对…") { devices.connect(peer.address, expectedID: peer.id.count == 64 ? peer.id : nil, pairing: true) }.disabled(!peer.compatible)
                        }
                    }.padding(12).launcherCard(radius: 10)
                }
                if devices.nearby.isEmpty {
                    ContentUnavailableView("暂无附近设备", systemImage: "network", description: Text("确认双方开启局域网功能；组播受限时可输入对方的 IP 和监听端口连接。"))
                }
            }
        }
    }
    private var pairedDevices: some View {
        HStack(spacing: 20) {
            VStack {
                ListFilter("搜索设备或地址", text: $query)
                List(selection: $devices.selection) {
                    ForEach(devices.devices.filter { query.isEmpty || ($0.name + $0.address.label).localizedStandardContains(query) }) { device in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(device.name).fontWeight(.medium)
                            Text(devices.status(device)).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 6).tag(device.id)
                    }
                }
            }.frame(width: 270)
            Divider()
            if let device = devices.devices.first(where: { $0.id == devices.selection }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VoiceTextField("设备名称", text: Binding(get: { devices.devices.first { $0.id == device.id }?.name ?? "" }, set: { devices.rename(device.id, to: $0) })).font(.title2)
                        Label(devices.status(device), systemImage: devices.connected.contains(device.id) ? "checkmark.shield" : "desktopcomputer")
                        Text(device.address.label).font(.callout.monospaced()).textSelection(.enabled)
                        Text("身份：\(device.id)").font(.caption.monospaced()).textSelection(.enabled)
                        if let date = device.lastConnected { Text("上次连接：\(date.formatted())").font(.caption).foregroundStyle(.secondary) }
                        HStack {
                            Button(devices.connected.contains(device.id) ? "断开连接" : device.trusted ? "连接" : "重新配对…") {
                                if devices.connected.contains(device.id) { devices.disconnect(device.id) } else { devices.connectDevice(device) }
                            }.disabled(!devices.enabled)
                            Button("选择文件发送…") { devices.chooseFiles(for: device.id) }.disabled(!devices.connected.contains(device.id))
                            ScreenPin(model, "device", device.id)
                        }
                        Text("将文件拖到此处可预填发送清单，再检查文件并点击发送。接收端仍须确认。本阶段支持每批 100 个普通文件、总计 10 GiB；文件夹请先压缩。")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding().frame(maxWidth: .infinity).launcherCard(radius: 10)
                            .dropDestination(for: URL.self) { urls, _ in devices.stageFiles(urls, for: device.id); return true }
                        HStack {
                            Button("查看传输历史") { historyDevice = device.id; devices.page = "历史记录"; historyType = "传输记录" }
                            Button("解除配对…", role: .destructive) { revoke = device }.disabled(!device.trusted)
                        }
                        ForEach(devices.tasks.filter { $0.deviceID == device.id && $0.activeOrResumable }) { record in LANTransferRow(record: record, devices: devices) }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { ContentUnavailableView("选择已配对设备", systemImage: "desktopcomputer", description: Text("配对记录独立保存，清空传输或连接历史不会解除配对。")) }
        }.disabled(store.isReadOnly)
    }
    private var transfers: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("中转会话到期后可自动续传。手动暂停后由发送方发起，接收方确认后继续。").foregroundStyle(.secondary)
                    Spacer()
                    ScreenPin(model, "transfers", "active", title: "贴传输状态卡片")
                }
                ForEach(devices.receiveRequests) { request in LANReceivePanel(request: request, devices: devices) }
                ForEach(devices.tasks) { record in LANTransferRow(record: record, devices: devices) }
                if devices.tasks.isEmpty { ContentUnavailableView("暂无传输任务", systemImage: "arrow.up.arrow.down", description: Text("连接设备后选择文件，确认清单再发送。")) }
            }
        }
    }
    private var inbox: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("只展示已校验并保存的接收批次；清理记录不会删除文件。").foregroundStyle(.secondary)
                ForEach(devices.history.filter { !$0.outgoing && $0.state == .completed }) { record in
                    GroupBox("\(record.deviceName) · \(record.createdAt.formatted())") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(record.receivedPaths, id: \.self) { path in
                                HStack {
                                    Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1)
                                    Spacer()
                                    Button("接力") { model.handoff.addFiles([URL(fileURLWithPath:path)],source:record.deviceName) }
                                    Button("打开") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                                    Button("Finder 定位") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                                    Button("复制路径") { model.copy(path) }
                                    Button("收藏") { favorite(path, pin: false) }
                                    Button("贴到屏幕") { favorite(path, pin: true) }
                                }
                            }
                            Button("整批加入接力盘",systemImage:"tray.and.arrow.down") {
                                model.handoff.addFiles(record.receivedPaths.map { URL(fileURLWithPath:$0) },source:record.deviceName)
                            }
                            Button("清理此记录…", role: .destructive) { clearIDs = [record.id]; clearConnections = false; clearing = true }
                        }.padding(8)
                    }
                }
            }
        }
    }
    private var filteredTransfers: [LANTransferRecord] {
        devices.history.filter { $0.state.terminal && (historyDays == 0 || $0.createdAt > Date().addingTimeInterval(-Double(historyDays) * 86400)) && (historyDevice.isEmpty || $0.deviceID == historyDevice)
            && (historyState == "全部" || $0.state.rawValue == historyState)
            && (historyDirection == "全部" || $0.outgoing == (historyDirection == "发送")) }
    }
    private var filteredConnections: [LANConnectionRecord] { devices.connections.filter { (historyDevice.isEmpty || $0.deviceID == historyDevice) && (historyDays == 0 || $0.date > Date().addingTimeInterval(-Double(historyDays) * 86400)) } }
    private var histories: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("记录类型", selection: $historyType) { Text("传输记录").tag("传输记录"); Text("连接记录").tag("连接记录") }.pickerStyle(.segmented).frame(width: 250)
                Picker("设备", selection: $historyDevice) { Text("全部设备").tag(""); ForEach(devices.devices) { Text($0.name).tag($0.id) } }.frame(maxWidth: 240)
                Picker("时间", selection: $historyDays) { Text("全部时间").tag(0); Text("最近 7 天").tag(7); Text("最近 30 天").tag(30) }.frame(width: 150)
                Spacer()
                Button("清空当前筛选记录…", role: .destructive) {
                    clearConnections = historyType == "连接记录"
                    clearIDs = Set(clearConnections ? filteredConnections.map(\.id) : filteredTransfers.filter { !$0.canResume }.map(\.id)); clearing = true
                }.disabled(store.isReadOnly)
            }
            if historyType == "传输记录" {
                HStack {
                    Picker("结果", selection: $historyState) { Text("全部").tag("全部"); ForEach(LANTransferState.allCases.filter(\.terminal), id: \.self) { Text($0.rawValue).tag($0.rawValue) } }
                    Picker("方向", selection: $historyDirection) { ForEach(["全部", "发送", "接收"], id: \.self) { Text($0).tag($0) } }
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if historyType == "传输记录" {
                        ForEach(filteredTransfers) { record in
                            LANTransferRow(record: record, devices: devices)
                            if !record.canResume {
                                Button("删除记录…", role: .destructive) { clearIDs = [record.id]; clearConnections = false; clearing = true }.font(.caption)
                            }
                        }
                    } else {
                        ForEach(filteredConnections) { record in
                            GroupBox {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(record.name + " · " + record.date.formatted()).font(.headline)
                                    Text(record.address.label + " · " + record.result).font(.caption).textSelection(.enabled)
                                    HStack {
                                        if let device = devices.devices.first(where: { $0.id == record.deviceID }) {
                                            Button("重新连接") { devices.connectDevice(device) }.disabled(!devices.enabled)
                                            ScreenPin(model, "device", device.id)
                                            Button("设备详情") { devices.selection = device.id; devices.page = "已配对设备" }
                                        } else { Text("尚未建立可信配对；请在附近设备或手动连接中验证。").font(.caption).foregroundStyle(.secondary) }
                                        Spacer()
                                        Button("删除记录…", role: .destructive) { clearIDs = [record.id]; clearConnections = true; clearing = true }
                                    }
                                }.padding(8)
                            }
                        }
                    }
                }
            }
        }
    }
    private var manualConnection: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("手动连接").font(.title2.bold())
            Text("输入另一台电脑的局域网 IP / 主机名和监听端口。首次连接前，请在对方开启 5 分钟配对窗口；连接后双方核对校验码。")
            VoiceTextField("IP 或主机名", text: $host).textFieldStyle(.roundedBorder)
            VoiceTextField("端口", text: $port).textFieldStyle(.roundedBorder)
            Text(devices.notice).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("取消") { manual = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("连接并验证") {
                    do { let address = try LANAddress.manual(host: host, port: port); devices.connect(address, pairing: true); manual = false }
                    catch { devices.notice = error.localizedDescription }
                }.buttonStyle(LauncherActionStyle())
            }
        }.padding(24).frame(width: 520)
    }
    private func updateSettings(_ change: (inout LANSettings) -> Void) { store.update { var value = devices.settings; change(&value); $0.lanSettings = value } }
    private func chooseReceiveDirectory() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.directoryURL = devices.receiveDirectory
        panel.begin { result in if result == .OK, let url = panel.url { updateSettings { $0.receiveDirectory = url.path } } }
    }
    private func favorite(_ path: String, pin: Bool) {
        do { let id = try store.addFavorite(url: URL(fileURLWithPath: path)); if pin { model.requestPin(kind: "favorite", id: id) } else { devices.notice = "已加入文件收藏。" } }
        catch { devices.notice = error.localizedDescription }
    }
}

struct LANSendSheet: View {
    @ObservedObject var devices: DeviceController
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("发送到 \(devices.devices.first { $0.id == devices.composerDeviceID }?.name ?? "设备")").font(.title2.bold())
            Text("对方确认后才发送。双方启用中转自动恢复时，已接受的任务会在会话到期后自动续传。").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(devices.draftFiles.enumerated()), id: \.offset) { index, file in
                        HStack {
                            Text(file.location).font(.caption.monospaced()).lineLimit(2)
                            Spacer()
                            Button("移除") { devices.draftFiles.remove(at: index) }
                        }
                    }
                }
            }.frame(minHeight: 100, maxHeight: 300)
            Text("\(devices.draftFiles.count) 个文件 · \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))").font(.caption)
            Text(devices.notice).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("取消") { devices.composerDeviceID = nil }.keyboardShortcut(.cancelAction)
                Button("添加文件…") { if let id = devices.composerDeviceID { devices.chooseFiles(for: id, appending: true) } }
                Spacer()
                if let device = devices.devices.first(where: { $0.id == devices.composerDeviceID }), !devices.connected.contains(device.id) {
                    Button("先连接") { devices.connectDevice(device) }.disabled(!devices.enabled)
                }
                Button("确认发送") { devices.sendDraft() }.buttonStyle(LauncherActionStyle())
                    .disabled(devices.draftFiles.isEmpty || !devices.connected.contains(devices.composerDeviceID ?? ""))
            }
        }.padding(24).frame(width: 640)
    }
    private var total: Int64 { devices.draftFiles.reduce(0) { $0 + ($1.stagedBytes ?? ((try? FileManager.default.attributesOfItem(atPath: $1.location)[.size]) as? NSNumber)?.int64Value ?? 0) } }
}

struct LANReceivePanel: View {
    let request: LANReceiveRequest
    @ObservedObject var devices: DeviceController
    @State private var destination: URL?
    var body: some View {
        let original = devices.jobs[request.id]?.partial?.deletingLastPathComponent()
        GroupBox("待确认接收 · \(devices.jobs[request.id]?.deviceName ?? "设备")") {
            VStack(alignment: .leading, spacing: 12) {
                Text("\(request.message.files?.count ?? 0) 个文件 · \(ByteCountFormatter.string(fromByteCount: devices.jobs[request.id]?.totalBytes ?? 0, countStyle: .file))")
                DisclosureGroup("查看文件列表") {
                    ForEach(request.message.files ?? []) { file in Text(file.name + " · " + ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)).font(.caption) }
                }
                Text("接收到：\((original ?? destination ?? devices.receiveDirectory).path)").font(.caption.monospaced()).textSelection(.enabled)
                Text(original == nil ? "校验完成后保存到独立目录。已启用中转自动恢复时，本次接收可跨会话继续。" : "将校验原接收目录并从已保存的位置继续。拒绝会清除本次临时文件。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("选择目录…") {
                        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
                        panel.directoryURL = destination ?? devices.receiveDirectory
                        panel.begin { result in if result == .OK { destination = panel.url } }
                    }.disabled(original != nil)
                    Spacer()
                    Button("拒绝") { Task { await devices.respondToReceive(request, destination: nil) } }
                    Button(original == nil ? "接收到此目录" : "确认续传") { Task { await devices.respondToReceive(request, destination: destination ?? devices.receiveDirectory) } }.buttonStyle(LauncherActionStyle())
                }
            }.padding(8)
        }
    }
}

struct TransferControls: View {
    let record: LANTransferRecord
    @ObservedObject var devices: DeviceController
    var body: some View {
        if (record.state == .transferring && record.supportsResume == true) || devices.isRenewing(record) {
            Button("暂停") { devices.pauseTransfer(record.id) }
        }
        if record.canResume, record.outgoing, !devices.isRenewing(record) {
            Button(record.state == .paused ? "继续" : "重试续传") { devices.retry(record) }
        }
        if record.activeOrResumable {
            Button("取消") { devices.cancelTransfer(record.id) }
        } else if record.outgoing {
            Button(record.state == .completed ? "再次发送…" : "重试…") { devices.retry(record) }
        }
    }
}

private extension LANTransferRecord {
    var progressText: String {
        let count = ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        let skipped = ByteCountFormatter.string(fromByteCount: resumedAt ?? 0, countStyle: .file)
        return "已确认 " + count + " / " + total + ((resumedAt ?? 0) > 0 ? " · 已跳过 " + skipped : "")
    }
}

struct LANTransferRow: View {
    let record: LANTransferRecord
    @ObservedObject var devices: DeviceController
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(record.deviceName, systemImage: record.outgoing ? "arrow.up.circle" : "arrow.down.circle")
                    Text(record.outgoing ? "发送" : "接收").foregroundStyle(.secondary)
                    Spacer()
                    Text(devices.transferPhase(record) + " · " + String(Int(record.progress * 100)) + "%").fontWeight(.medium)
                }
                Text(record.files.isEmpty ? record.sources.map(\.name).joined(separator: "、") : record.files.map(\.name).joined(separator: "、")).font(.caption).lineLimit(2)
                ProgressView(value: record.progress)
                HStack {
                    Text(record.progressText)
                    if !record.state.terminal, record.speed > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(record.speed), countStyle: .file))/秒 · 约 \(Int(Double(max(0, record.totalBytes - record.completedBytes)) / record.speed)) 秒")
                    }
                    Spacer()
                    Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                }.font(.caption).foregroundStyle(.secondary)
                if !record.detail.isEmpty { Text(devices.isRenewing(record) ? "正在重新连接中转，核对进度后自动续传。" : record.detail).font(.caption).textSelection(.enabled) }
                HStack {
                    TransferControls(record: record, devices: devices)
                    if let path = record.receivedPaths.first { Button("Finder 查看接收目录") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
                }
            }.padding(8)
        }
    }
}

struct DeviceCardContent: View {
    let card: CardPlacement
    @ObservedObject var model: LauncherModel
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var devices: DeviceController
    var body: some View {
        if let device = devices.devices.first(where: { $0.id == card.sourceID }) {
            let job = devices.currentTransfer(for: device.id)
            VStack(alignment: .leading, spacing: 5) {
                Text(devices.status(device)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if card.size.showsDetails { Text(device.address.label).font(.caption.monospaced()).lineLimit(2) }
                if let job {
                    ProgressView(value: job.progress)
                    HStack {
                        Text(devices.transferPhase(job) + " · " + String(Int(job.progress * 100)) + "%").font(.caption)
                        Spacer()
                        TransferControls(record: job, devices: devices).controlSize(.small)
                    }
                    if card.size.showsDetails {
                        Text(job.files.map(\.name).joined(separator: "、")).font(.caption).lineLimit(2)
                        Text(job.progressText).font(.caption)
                    }
                }
                Spacer(minLength: 0)
                HStack {
                    if job != nil {
                        Button("查看任务") { model.manage(.devices); devices.page = "传输任务" }
                    } else {
                        Button(devices.connected.contains(device.id) ? "发送文件…" : device.trusted ? "连接" : "配对…") {
                            if devices.connected.contains(device.id) { devices.chooseFiles(for: device.id) }
                            else if devices.enabled { devices.connectDevice(device) }
                            else { model.manage(.devices, objectID: device.id); devices.notice = "请先开启局域网功能。" }
                        }
                    }
                    Menu {
                        Button("设备详情…") { model.manage(.devices, objectID: device.id) }
                        Button("传输与历史…") { model.manage(.devices, objectID: device.id); devices.page = "历史记录" }
                        if devices.connected.contains(device.id) { Button("断开连接") { devices.disconnect(device.id) } }
                        if let record = devices.history.first(where: { $0.deviceID == device.id && $0.outgoing && [.failed, .cancelled, .rejected].contains($0.state) }) {
                            Button("重试上次失败传输…") { devices.retry(record) }
                        }
                    } label: { Image(systemName: "ellipsis") }.frame(width: 24)
                }.controlSize(.small)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
                .onChange(of: devices.notice) { _, text in model.notice = text }
                .dropDestination(for: URL.self) { urls, _ in devices.stageFiles(urls, for: device.id); return true }
        } else { MissingCardView() }
    }
}

struct TransferStatusCard: View {
    let size: CardSize
    @ObservedObject var model: LauncherModel
    @ObservedObject var devices: DeviceController
    var body: some View {
        if let record = devices.currentTransfer() ?? devices.history.first {
            let title = "\(record.deviceName) · \(devices.transferPhase(record)) · \(Int(record.progress * 100))%"
            Text(title).font(size.showsDetails ? .headline : .caption).lineLimit(1)
            if size.showsDetails {
                Text(record.files.map(\.name).joined(separator: "、")).font(.caption).lineLimit(3)
            }
            ProgressView(value: record.progress)
            if size.showsDetails {
                Text(record.progressText).font(.caption)
                Text(devices.isRenewing(record) ? "正在重新连接中转，核对进度后自动续传。" : record.detail).font(.caption).lineLimit(3)
            }
            Spacer(minLength: 0)
            HStack {
                TransferControls(record: record, devices: devices)
                Button("查看任务") { model.manage(.devices); devices.page = "传输任务" }
            }.controlSize(.small)
        } else {
            Text("暂无传输任务").foregroundStyle(.secondary)
            Spacer()
            Button("设备与传输…") { model.manage(.devices) }
        }
    }
}
