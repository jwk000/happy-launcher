import Foundation

enum BuiltinCommands {
    static let initial = [
        LauncherCommand(id: "open-textedit", name: "打开 TextEdit", description: "示例：通过 shell 启动 macOS 自带应用。", script: "open -a TextEdit"),
        LauncherCommand(id: "print-date", name: "打印当前时间", description: "示例：执行普通 shell 命令并显示输出。", script: "date")
    ]
}
