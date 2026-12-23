import Foundation

enum TranslationPack: String, CaseIterable, Identifiable, Sendable {
    case toEnglish = "zh_en", toChinese = "en_zh"
    var id: Self { self }
    var source: TranslationLanguage { self == .toEnglish ? .chinese : .english }
    var target: TranslationLanguage { self == .toEnglish ? .english : .chinese }
    var title: String { source.title + " → " + target.title }
    var size: String { self == .toEnglish ? "74.5 MB" : "70.7 MB" }
    func folder(in directory: URL) -> URL { directory.appendingPathComponent("translate-\(rawValue)-1_9") }

    enum Status { case absent, incomplete, installed }

    func status(in directory: URL) -> Status {
        let files = FileManager.default, model = folder(in: directory)
        guard files.fileExists(atPath: model.path) else { return .absent }
        guard files.isExecutableFile(atPath: directory.appendingPathComponent("runtime/bin/python").path),
              ["model/model.bin", "model/shared_vocabulary.json", "model/config.json", "sentencepiece.model"]
                .allSatisfy({ files.isReadableFile(atPath: model.appendingPathComponent($0).path) })
        else { return .incomplete }
        return .installed
    }

    static var installer: URL? {
        var bundle = Bundle.main
        #if SWIFT_PACKAGE
        if bundle.bundleURL.pathExtension != "app" { bundle = .module }
        #endif
        return bundle.url(forResource: "InstallTranslation", withExtension: "sh")
    }
}

@MainActor @Observable
final class TranslationPackages {
    let directory: URL
    private(set) var states: [TranslationPack: TranslationPack.Status] = [:]
    private(set) var installing: TranslationPack?
    private(set) var progress = ""
    private(set) var message = ""
    private var task: Task<Void, Never>?
    var installedCount: Int { states.values.filter { $0 == .installed }.count }

    init(directory: URL = OfflineTranslation.directory) {
        self.directory = directory
        refresh()
    }

    func refresh() {
        states = Dictionary(uniqueKeysWithValues: TranslationPack.allCases.map { ($0, $0.status(in: directory)) })
    }

    func install(_ pack: TranslationPack) {
        guard installing == nil else { return }
        guard !Privacy.privateMode else { message = "隐私模式下不能下载翻译包。"; return }
        guard let script = TranslationPack.installer else { message = "找不到安装组件，请重新安装应用。"; return }
        message = ""
        installing = pack
        progress = "检查运行环境"
        task = Task {
            defer { refresh(); installing = nil; task = nil; progress = "" }
            do {
                let result = try await ProcessRunner.run(
                    executable: "/bin/bash", arguments: [script.path, directory.path, pack.rawValue],
                    environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
                                  "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LANG": "en_US.UTF-8"],
                    inheritEnvironment: false
                ) { [weak self] line in
                    for step in ["准备共享运行环境", "下载并校验翻译包", "解压并验证模型"] where line.contains(step) {
                        await self?.update(step)
                    }
                }
                try Task.checkCancellation()
                guard result.exitCode == 0, pack.status(in: directory) == .installed else {
                    message = "「\(pack.title)」\(progress)失败，请检查网络和磁盘空间后重试。"
                    return
                }
                message = "已安装「\(pack.title)」，下次翻译将直接在本机完成。"
            } catch {
                message = Task.isCancelled ? "已取消安装。" : "无法启动翻译包安装程序。"
            }
        }
    }

    private func update(_ step: String) { progress = step }
    func cancel() { task?.cancel() }

    func remove(_ pack: TranslationPack) {
        guard installing == nil else { return }
        defer { refresh() }
        do {
            try FileManager.default.trashItem(at: pack.folder(in: directory), resultingItemURL: nil)
            message = "「\(pack.title)」已移到废纸篓。此方向现在只能在线翻译。"
        } catch {
            message = "未能移除翻译包，请检查文件权限。"
        }
    }
}
