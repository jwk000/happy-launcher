import SwiftUI

struct TranslationView: View {
    let model: LauncherModel
    let surface: QuickTranslation.Surface
    @State private var copied = false
    @State private var showingPackages = false

    private var translation: QuickTranslation { model.translation }
    private var compact: Bool { surface == .panel }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 18) {
            if !compact {
                HStack {
                    ToolNavigation(model: model, family: .text)
                    Spacer()
                    Button("安装翻译包", systemImage: "arrow.down.circle") {
                        if translation.needsPermission { translation.cancel() }
                        translation.packages.refresh()
                        showingPackages = true
                    }
                    Button("悬浮窗", systemImage: "pip.enter") { model.desktop.show(.translation) }
                }
            }
            languages
            let layout = compact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))
            layout {
                original
                result
            }
            HStack {
                Button(compact ? "翻译剪贴板" : "粘贴原文", systemImage: "doc.on.clipboard") {
                    translation.readClipboard(translate: compact)
                }
                if !compact {
                    TextTransferMenu(model: model, toTranslation: false, input: translation.input, output: translation.output)
                        .disabled(translation.request != nil)
                }
                Spacer()
                if translation.request != nil {
                    Button("取消") { translation.cancel() }
                } else {
                    Button("翻译", systemImage: "arrow.right") { translation.start(on: surface) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(LauncherActionStyle(compact: compact))
                        .disabled(!translation.hasInput)
                        .help("翻译原文 ⌘↩")
                }
            }
            if !compact {
                HStack {
                    Label("已安装 \(translation.packages.installedCount) 个离线包", systemImage: "internaldrive")
                    Divider().frame(height: 12)
                    Text("未安装对应方向时，仅可使用 MyMemory 在线翻译。")
                }.font(.callout).foregroundStyle(.secondary)
            }
        }
        .controlSize(compact ? .small : .regular)
        .padding(compact ? 0 : 24)
        .sheet(isPresented: $showingPackages) {
            TranslationPackageView(translation: translation).launcherPresentation()
        }
        .onAppear { translation.packages.refresh() }
        .onChange(of: translation.output) { copied = false }
        .onDisappear { if translation.request?.surface == surface { translation.cancel() } }
    }

    private var languages: some View {
        @Bindable var desk = translation
        return HStack(spacing: 10) {
            Picker("原文语言", selection: $desk.source) {
                Text(desk.detected.map { "自动 · " + $0.title } ?? "自动识别").tag(nil as TranslationLanguage?)
                languageOptions
            }
            Button { desk.swap() } label: { Image(systemName: "arrow.left.arrow.right") }
                .buttonStyle(.plain).foregroundStyle(Color.launcherAccent)
                .disabled(desk.destination == nil || (desk.source ?? desk.detected) == nil)
                .help("交换语言，使用译文作为新原文")
            Picker("译文语言", selection: $desk.target) {
                Text(desk.destination.map { "自动 · " + $0.title } ?? "中英互译").tag(nil as TranslationLanguage?)
                languageOptions
            }
        }.labelsHidden().frame(maxWidth: compact ? .infinity : 440)
    }

    private var languageOptions: some View {
        ForEach(TranslationLanguage.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
    }

    private var original: some View {
        @Bindable var desk = translation
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("原文").font(.headline)
                Spacer()
                Button("清空") { desk.clear() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .font(.callout)
            TextEditor(text: $desk.input).scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if desk.input.isEmpty {
                        Text("输入或粘贴文字").foregroundStyle(.tertiary)
                            .padding(.horizontal, 5).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("翻译原文")
        }.font(.system(size: compact ? 14 : 17))
            .padding(compact ? 10 : 18).launcherCard()
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("译文").font(.headline).foregroundStyle(Color.launcherAccent)
                if !translation.output.isEmpty {
                    Text(translation.usedOfflineModel ? "Argos 离线" : "MyMemory 在线")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(copied ? "已复制" : "复制译文", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    model.copy(translation.output)
                    copied = true
                }.buttonStyle(.plain).disabled(translation.output.isEmpty)
            }
            .font(.callout)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if translation.needsPermission {
                        Text("此方向未安装离线包。允许将原文发送至 MyMemory 在线翻译吗？")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("仅允许本次") { translation.allowOnline(remember: false) }
                            Button("始终允许") { translation.allowOnline(remember: true) }
                                .help("可在「安装翻译包」中撤销")
                        }
                    } else if translation.request != nil {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(translation.runningOffline ? "正在离线翻译…" : "MyMemory 在线翻译中…").foregroundStyle(.secondary)
                        }
                    } else if !translation.message.isEmpty {
                        Text(translation.message).font(.callout).foregroundStyle(.secondary)
                    } else if translation.output.isEmpty {
                        Text("译文将在这里显示").foregroundStyle(.tertiary)
                    } else {
                        Text(verbatim: translation.output).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.font(.system(size: compact ? 14 : 17))
            .padding(compact ? 10 : 18).launcherCard()
    }
}

struct TranslationPackageView: View {
    let translation: QuickTranslation
    private var packages: TranslationPackages { translation.packages }
    @Environment(\.dismiss) private var dismiss
    @State private var removing: TranslationPack?
    @VaultSetting(OnlineTranslation.consentKey) private var allowOnline = false
    @VaultSetting(Privacy.mode) private var privateMode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                LauncherHeading(title: "安装翻译包", icon: "arrow.down.circle")
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("每个包只支持一个方向。安装后优先离线翻译，未安装的方向只能在线翻译。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 16) {
                ForEach(TranslationPack.allCases) { pack in
                    if pack != TranslationPack.allCases.first { Divider() }
                    row(pack)
                }
            }.padding(18).launcherCard()
            if translation.request != nil {
                Text("本次翻译结束后即可更改翻译包。").font(.callout).foregroundStyle(.secondary)
            } else if !packages.message.isEmpty {
                Text(packages.message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("未安装对应包时，允许直接使用 MyMemory 在线翻译", isOn: $allowOnline)
                    .toggleStyle(.switch).disabled(privateMode)
                Text(privateMode ? "隐私模式已阻止翻译包下载和在线翻译。" :
                     "在线翻译会发送原文及语言方向。关闭此开关后，每次发送前都会询问。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Text("翻译包由 Argos 提供，仅保存在这台 Mac。首次安装可能还需下载共享的 Python 运行环境。移除单个包会保留运行环境。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24).frame(width: 560)
        .alert("移除离线翻译包？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { pack in
            Button("取消", role: .cancel) {}
            Button("移到废纸篓", role: .destructive) { packages.remove(pack) }
        } message: { pack in
            Text("移除「\(pack.title)」后，该方向只能使用在线翻译。")
        }
    }

    private func row(_ pack: TranslationPack) -> some View {
        let installed = packages.states[pack] == .installed
        let incomplete = packages.states[pack] == .incomplete
        return HStack(spacing: 14) {
            Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.title2).foregroundStyle(installed ? Color.launcherAccent : .secondary)
            VStack(alignment: .leading, spacing: 5) {
                Text(pack.title).font(.headline)
                if packages.installing == pack {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(packages.progress).font(.callout)
                    }
                } else {
                    Text(installed ? "已安装 · 支持离线翻译" : incomplete ? "安装不完整" : "未安装 · 下载 " + pack.size)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if packages.installing == pack {
                Button("取消") { packages.cancel() }
            } else if installed {
                Button("移除…") { removing = pack }
                    .disabled(packages.installing != nil || translation.request != nil)
            } else {
                Button(incomplete ? "修复" : "安装") { packages.install(pack) }
                    .buttonStyle(LauncherActionStyle())
                    .disabled(privateMode || packages.installing != nil || translation.request != nil)
            }
        }
    }
}
