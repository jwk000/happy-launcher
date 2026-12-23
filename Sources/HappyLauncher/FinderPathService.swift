import AppKit

@MainActor
enum FinderPathService {
    static func copy(from source: NSPasteboard, to destination: NSPasteboard, shell: Bool) throws {
        let paths = SelectionInput.read(source).files
        guard !paths.isEmpty, paths.allSatisfy({ ($0 as NSString).isAbsolutePath }) else {
            throw WorkspaceError.message("请先在 Finder 中选择文件或文件夹。")
        }
        let text = shell ? paths.map(BeyondCompare.shellQuoted).joined(separator: " ") : paths.joined(separator: "\n")
        destination.clearContents()
        guard destination.setString(text, forType: .string) else {
            throw WorkspaceError.message("无法写入剪贴板，请重试。")
        }
    }
}
