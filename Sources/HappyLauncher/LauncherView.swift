import SwiftUI

struct LauncherView: View {
    @ObservedObject var viewModel: LauncherViewModel
    @State private var isShowingDeleteConfirmation = false

    var body: some View {
        HStack(spacing: 0) {
            commandList

            Divider()

            detailPanel
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var commandList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("HappyLauncher")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                Button {
                    viewModel.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("重新读取配置")
            }

            Text(viewModel.configPath.isEmpty ? "commands.json" : viewModel.configPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)

            Button {
                viewModel.createCommand()
            } label: {
                Label("新建命令", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            List(viewModel.commands, selection: $viewModel.selectedCommand) { command in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(command.name)
                            .font(.body)
                            .fontWeight(.medium)

                        if let description = command.description, !description.isEmpty {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }

                    Spacer(minLength: 8)
                }
                .padding(.vertical, 5)
                .tag(command)
            }
            .listStyle(.sidebar)
        }
        .padding(18)
        .frame(width: 280)
    }

    private var detailPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            if viewModel.selectedCommand == nil {
                ContentUnavailableView("未选择命令", systemImage: "terminal", description: Text("请在左侧选择或新建一条命令。"))
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Label("命令编辑", systemImage: "square.and.pencil")
                        .font(.title3)
                        .fontWeight(.semibold)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("标题")
                            .font(.headline)

                        TextField("命令标题", text: $viewModel.editingName)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("描述")
                            .font(.headline)

                        TextField("可选描述", text: $viewModel.editingDescription)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Label("脚本", systemImage: "terminal")
                            .font(.headline)

                        TextEditor(text: $viewModel.editingScript)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: 140)
                            .scrollContentBackground(.hidden)
                            .padding(8)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

            HStack {
                Text(viewModel.statusText)
                    .foregroundStyle(viewModel.isRunning ? .orange : .secondary)

                Spacer()

                Button(role: .destructive) {
                    isShowingDeleteConfirmation = true
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .disabled(viewModel.selectedCommand == nil || viewModel.isRunning)
                .confirmationDialog(
                    "确认删除命令？",
                    isPresented: $isShowingDeleteConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("删除", role: .destructive) {
                        viewModel.deleteSelectedCommand()
                    }

                    Button("取消", role: .cancel) {}
                } message: {
                    Text("删除后会立即保存到配置文件。")
                }

                Button {
                    viewModel.saveSelectedCommand()
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(viewModel.selectedCommand == nil || viewModel.isRunning)

                Button {
                    viewModel.runSelectedCommand()
                } label: {
                    Label(viewModel.isRunning ? "执行中" : "执行", systemImage: "play.fill")
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(viewModel.selectedCommand == nil || viewModel.isRunning)
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("输出", systemImage: "doc.text")
                    .font(.headline)

                ScrollView {
                    Text(viewModel.outputText.isEmpty ? "选择一条命令后点击执行。" : viewModel.outputText)
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
