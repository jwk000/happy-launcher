import AppKit
import SwiftUI

struct LauncherView: View {
    @ObservedObject var viewModel: LauncherViewModel
    @ObservedObject var hotKey: GlobalHotKey
    let openSettings: () -> Void
    let model: LauncherModel
    @State private var commandToDelete: LauncherCommand?
    @State private var isShowingDeleteConfirmation = false
    @State private var parametersExpanded = false

    var body: some View {
        HStack(spacing: 0) {
            commandList
            Divider()
            detailPanel
        }
        .onChange(of: viewModel.searchText) { _, _ in
            if !viewModel.searchText.isEmpty { viewModel.selectedCommand = viewModel.filteredCommands.first }
        }
    }

    private var commandList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    LauncherHeading(title: "命令与脚本", icon: "terminal")
                    Text("脚本、工作流与网址").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { viewModel.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("重新读取配置").accessibilityLabel("重新读取配置")
                    .buttonStyle(.borderless).disabled(viewModel.isRunning)
            }
            ListFilter("搜索名称、描述或别名", text: $viewModel.searchText, focusToken: viewModel.focusSearchToken)
                .onSubmit { viewModel.runSearchResult() }
                .onKeyPress(.downArrow) { moveSearchSelection(1); return .handled }
                .onKeyPress(.upArrow) { moveSearchSelection(-1); return .handled }
                .accessibilityIdentifier("commandSearch")
            HStack {
                Text("\(viewModel.filteredCommands.count) 条命令").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { viewModel.createCommand() } label: { Label("新建", systemImage: "plus") }
                    .buttonStyle(LauncherActionStyle()).disabled(viewModel.isRunning)
            }
            List(selection: Binding(
                get: { viewModel.selectedCommand?.id },
                set: { id in viewModel.selectedCommand = viewModel.commands.first { $0.id == id } }
            )) {
                ForEach(viewModel.filteredCommands) { command in
                    HStack(spacing: 8) {
                        Image(systemName: commandIcon(command.resolvedKind))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: 30, height: 34)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(command.name).foregroundStyle(Color.primary).fontWeight(.semibold).lineLimit(1).help(command.name)
                            Text(([command.resolvedKind.title] + (command.aliases ?? [])).joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if let description = command.description, !description.isEmpty {
                                Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                        Button {
                            commandToDelete = command
                            isShowingDeleteConfirmation = true
                        } label: { Image(systemName: "trash").foregroundStyle(.secondary) }
                            .help("删除：\(command.name)").accessibilityLabel("删除：\(command.name)")
                        Button { viewModel.run(command: command) } label: {
                            Image(systemName: "play.fill").foregroundStyle(.primary)
                        }
                        .help("运行：\(command.name)").accessibilityLabel("运行：\(command.name)")
                    }
                    .buttonStyle(.borderless)
                    .tint(.primary)
                    .disabled(viewModel.isRunning)
                    .padding(.vertical, 5)
                    .tag(command.id)
                }
                .onMove(perform: viewModel.moveCommands)
                .moveDisabled(!viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || viewModel.isRunning)
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if viewModel.filteredCommands.isEmpty {
                    Text("没有匹配的命令").foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text("全局唤起")
                Spacer()
                Button(hotKey.choice.title, systemImage: "gearshape", action: openSettings)
                    .help("在设置中更改全局唤起快捷键")
            }
            if !hotKey.errorMessage.isEmpty {
                Text(hotKey.errorMessage).font(.caption).foregroundStyle(.red)
            }
            Label("自动保存到加密数据库", systemImage: "lock.shield")
                .font(.caption2).foregroundStyle(.secondary).help(viewModel.configPath)
        }
        .padding(20).frame(width: 300)
        .background(Color.launcherPanel.opacity(0.32))
        .confirmationDialog("确认删除命令？", isPresented: $isShowingDeleteConfirmation, titleVisibility: .visible) {
            if let commandToDelete {
                Button("删除", role: .destructive) { viewModel.deleteCommand(commandToDelete) }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("删除后会立即保存到加密数据库。") }
    }

    private var detailPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.selectedCommand?.name ?? "命令详情").font(.title2.bold()).lineLimit(1)
                    Text("编辑命令 · 修改自动保存").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ScreenPin(model, "command", viewModel.selectedCommand?.id)
                Button { viewModel.runSelectedCommand() } label: { Label("运行", systemImage: "play.fill") }
                    .buttonStyle(LauncherActionStyle())
                    .controlSize(.large)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(viewModel.selectedCommand == nil || viewModel.isRunning)
            }
            VSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if viewModel.selectedCommand != nil {
                            commandEditor.disabled(viewModel.isRunning)
                        } else {
                            ContentUnavailableView("未选择命令", systemImage: "terminal", description: Text("搜索、选择或新建一条命令。"))
                        }
                        inputEditor
                    }.padding(.trailing, 8).padding(.bottom, 12).padding(.top, 2)
                }.frame(minHeight: 240)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("运行输出", systemImage: "terminal").font(.headline)
                        Spacer()
                        if viewModel.isRunning {
                            ProgressView().controlSize(.small)
                            Button(viewModel.cancellationRequested ? "取消中…" : "取消运行") { viewModel.cancelRun() }.disabled(viewModel.cancellationRequested)
                        }
                        Text(viewModel.statusText).font(.caption)
                            .foregroundStyle(viewModel.isRunning ? .orange : .secondary)
                            .lineLimit(2).help(viewModel.statusText)
                    }
                    ScrollView {
                        Text(viewModel.outputText.isEmpty ? "运行结果将显示在这里。" : viewModel.outputText)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(viewModel.outputText.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).padding(12)
                    }
                    .launcherCard(radius: 8)
                }.padding(.top, 12)
                    .frame(minHeight: 130, idealHeight: 170,
                           maxHeight: viewModel.outputText.isEmpty && !viewModel.isRunning ? 150 : .infinity)
            }
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var commandEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Label("基本信息", systemImage: "slider.horizontal.3").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                    GridRow {
                        Text("标题").foregroundStyle(.secondary)
                        VoiceTextField("命令标题", text: $viewModel.editingName).accessibilityLabel("标题")
                    }
                    GridRow {
                        Text("描述").foregroundStyle(.secondary)
                        VoiceTextField("添加简短说明（可选）", text: $viewModel.editingDescription).accessibilityLabel("描述")
                    }
                    GridRow {
                        Text("别名").foregroundStyle(.secondary)
                        VoiceTextField("例如 build, bd；用逗号或空格分隔", text: $viewModel.editingAliases).accessibilityLabel("别名")
                    }
                }
            }.modifier(EditorCard())
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("执行内容", systemImage: commandIcon(viewModel.editingKind)).font(.headline)
                    Spacer()
                    Picker("类型", selection: $viewModel.editingKind) {
                        ForEach(CommandKind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 230)
                }
                switch viewModel.editingKind {
                case .shell:
                    scriptEditor($viewModel.editingScript, height: 160)
                case .quicklink:
                    VoiceTextField("https://example.com/search?q={query}", text: $viewModel.editingURL)
                        .accessibilityLabel("网址模板")
                    Text("用 {参数名} 插入运行参数，{input} 插入选中文字，{file} 插入首个文件路径。内容会自动进行网址编码。")
                        .font(.caption).foregroundStyle(.secondary)
                case .workflow:
                    workflowEditor
                }
                if viewModel.editingKind != .quicklink {
                    DisclosureGroup("参数与选中内容用法") {
                        Text("参数：\"$HL_PARAM_query\"（query 换成参数名）\n选中文字：\"$HL_INPUT\"\n首个文件：\"$HL_FILE\"\n全部文件：\"$HL_FILES\"（每行一个路径）\n上一步输出：\"$HL_PREVIOUS_OUTPUT\"\n请保留双引号，以正确处理空格和特殊字符。")
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(.top, 6)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }.modifier(EditorCard())
            parameterEditor.modifier(EditorCard())
        }.textFieldStyle(.roundedBorder)
    }

    private func commandIcon(_ kind: CommandKind) -> String {
        switch kind {
        case .shell: "terminal"
        case .workflow: "square.stack.3d.up"
        case .quicklink: "link"
        }
    }

    private var workflowEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("按顺序执行；某一步失败时停止。每一步独立运行，可读取上一步的输出。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach($viewModel.editingSteps) { $step in
                VStack(spacing: 6) {
                    HStack {
                        VoiceTextField("步骤名称", text: $step.name)
                        Button { moveStep(step.id, by: -1) } label: { Image(systemName: "arrow.up") }
                            .disabled(viewModel.editingSteps.first?.id == step.id).help("上移步骤")
                        Button { moveStep(step.id, by: 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(viewModel.editingSteps.last?.id == step.id).help("下移步骤")
                        Button(role: .destructive) { viewModel.editingSteps.removeAll { $0.id == step.id } } label: {
                            Image(systemName: "trash")
                        }.help("删除步骤")
                    }
                    scriptEditor($step.script, height: 80)
                }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            Button("添加步骤", systemImage: "plus") { viewModel.editingSteps.append(WorkflowStep()) }
        }
    }

    private var parameterEditor: some View {
        DisclosureGroup(isExpanded: $parametersExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("运行前填写，支持默认值和必填项。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("添加参数", systemImage: "plus") {
                        var index = 1
                        while viewModel.editingParameters.contains(where: { $0.name == "arg\(index)" }) { index += 1 }
                        viewModel.editingParameters.append(CommandParameter(name: "arg\(index)", label: "参数 \(index)"))
                    }
                }
                ForEach($viewModel.editingParameters) { $parameter in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("参数名").font(.caption).foregroundStyle(.secondary)
                                VoiceTextField("例如 query", text: $parameter.name).accessibilityLabel("参数名")
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text("显示名称").font(.caption).foregroundStyle(.secondary)
                                VoiceTextField("运行时显示的名称", text: $parameter.label).accessibilityLabel("显示名称")
                            }
                        }
                        HStack {
                            Picker("类型", selection: $parameter.type) {
                                ForEach(ParameterType.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.frame(width: 170)
                            Toggle("必填", isOn: $parameter.required)
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.editingParameters.removeAll { $0.id == parameter.id }
                        } label: { Image(systemName: "trash") }
                            .help("删除参数").accessibilityLabel("删除参数：\(parameter.label)")
                    }
                    if parameter.type == .choice {
                        VoiceTextField("选项，用逗号分隔", text: Binding(
                            get: { parameter.options.joined(separator: ",") },
                            set: { parameter.options = $0.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                        ))
                    }
                    if parameter.type != .password {
                        VoiceTextField("默认值（可选）", text: $parameter.defaultValue)
                    } else {
                        Text("密码仅本次运行使用，不保存到配置。表单会在关闭后清空。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(12).launcherCard(radius: 8)
            }
        }.padding(.top, 12)
        } label: {
            HStack(spacing: 8) {
                Label("运行参数", systemImage: "list.bullet.rectangle").font(.headline)
                Text("\(viewModel.editingParameters.count) 项")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var inputEditor: some View {
        DisclosureGroup("选中内容（\(viewModel.input.files.count) 个文件\(viewModel.input.text.isEmpty ? "" : "，含文字")）") {
            VStack(alignment: .leading, spacing: 8) {
                Text("在其他应用选中文字，或在 Finder 选中文件，使用“服务 → 用 HappyLauncher 处理”。也可以粘贴或选择文件。")
                    .font(.caption).foregroundStyle(.secondary)
                VoiceTextEditor(text: $viewModel.input.text).frame(height: 70).padding(6).launcherCard(radius: 8)
                ForEach(Array(viewModel.input.files.enumerated()), id: \.offset) { _, path in
                    Text(path).font(.caption).lineLimit(2).textSelection(.enabled)
                }
                HStack {
                    Button("从剪贴板读取") { viewModel.input = SelectionInput.read(.general) }
                    Button("选择文件…") {
                        let panel = NSOpenPanel()
                        panel.allowsMultipleSelection = true
                        panel.canChooseDirectories = true
                        panel.begin { response in
                            if response == .OK { viewModel.input.files = panel.urls.map(\.path) }
                        }
                    }
                    Button("清空") { viewModel.input = CommandInput() }
                }
            }.padding(.top, 8)
        }.modifier(EditorCard())
    }

    private func scriptEditor(_ text: Binding<String>, height: CGFloat = 120) -> some View {
        VoiceTextEditor(text: text)
            .font(.system(.body, design: .monospaced)).frame(height: height)
            .scrollContentBackground(.hidden).padding(8)
            .launcherCard(radius: 8)
            .accessibilityLabel("脚本内容")
    }

    private func moveStep(_ id: String, by offset: Int) {
        guard let index = viewModel.editingSteps.firstIndex(where: { $0.id == id }),
              viewModel.editingSteps.indices.contains(index + offset) else { return }
        viewModel.editingSteps.swapAt(index, index + offset)
    }

    private func moveSearchSelection(_ offset: Int) {
        let commands = viewModel.filteredCommands
        guard !commands.isEmpty else { return }
        let current = commands.firstIndex { $0.id == viewModel.selectedCommand?.id } ?? 0
        viewModel.selectedCommand = commands[min(max(current + offset, 0), commands.count - 1)]
    }
}

private struct EditorCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .launcherCard(radius: 12)
    }
}

struct RunCommandView: View {
    @ObservedObject var viewModel: LauncherViewModel
    let command: LauncherCommand
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("运行：\(command.name)").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(command.parameters ?? []) { parameter in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(parameter.label + (parameter.required ? " *" : ""))
                            parameterField(parameter)
                        }
                    }
                    if !viewModel.input.isEmpty || (command.urlTemplate ?? "").contains("{input}") {
                        Text("选中文字 / 输入内容").font(.headline)
                        VoiceTextEditor(text: $viewModel.input.text).frame(height: 80).padding(6).launcherCard(radius: 8)
                        ForEach(Array(viewModel.input.files.enumerated()), id: \.offset) { _, path in
                            Text(path).font(.caption).textSelection(.enabled)
                        }
                        Button("清空选中内容") { viewModel.input = CommandInput() }
                    }
                    if command.resolvedKind == .quicklink {
                        Text("网址模板：\(command.urlTemplate ?? "")")
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.padding(2)
            }
            if !viewModel.runError.isEmpty { Text(viewModel.runError).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(command.resolvedKind == .quicklink ? "打开网址" : "执行") { viewModel.submitPendingCommand() }
                    .buttonStyle(LauncherActionStyle()).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 520, height: 420).textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private func parameterField(_ parameter: CommandParameter) -> some View {
        let value = Binding(get: { viewModel.runValues[parameter.name] ?? "" }, set: { viewModel.runValues[parameter.name] = $0 })
        switch parameter.type {
        case .text: VoiceTextField(parameter.label, text: value)
        case .password: SecureField(parameter.label, text: value)
        case .choice:
            Picker(parameter.label, selection: value) {
                Text("请选择").tag("")
                ForEach(Array(Set(parameter.options.filter { !$0.isEmpty })).sorted(), id: \.self) { Text($0).tag($0) }
            }.labelsHidden()
        }
    }
}
