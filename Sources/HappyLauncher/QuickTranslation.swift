import AppKit
import NaturalLanguage

enum TranslationLanguage: String, CaseIterable {
    case chinese = "zh-Hans", traditional = "zh-Hant", english = "en", japanese = "ja", korean = "ko"
    case french = "fr", german = "de", spanish = "es", italian = "it", portuguese = "pt", russian = "ru"

    var title: String {
        switch self {
        case .chinese: "简体中文"
        case .traditional: "繁体中文"
        case .english: "英语"
        case .japanese: "日语"
        case .korean: "韩语"
        case .french: "法语"
        case .german: "德语"
        case .spanish: "西班牙语"
        case .italian: "意大利语"
        case .portuguese: "葡萄牙语"
        case .russian: "俄语"
        }
    }

    var defaultTarget: Self { self == .chinese || self == .traditional ? .english : .chinese }

    static func detect(_ input: String) -> Self? {
        let sample = String(input.prefix(1024))
        // Product names and code can outweigh a short Chinese sentence in the recognizer.
        if sample.range(of: #"[\p{sc=Hiragana}\p{sc=Katakana}]"#, options: .regularExpression) != nil { return .japanese }
        if sample.range(of: #"\p{sc=Hangul}"#, options: .regularExpression) != nil { return .korean }
        let han = sample.replacingOccurrences(of: #"[^\p{sc=Han}]"#, with: "", options: .regularExpression)
        if !han.isEmpty {
            return han.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) == han
                ? .chinese : .traditional
        }
        let detected = NLLanguageRecognizer.dominantLanguage(for: sample).flatMap { Self(rawValue: $0.rawValue) }
        if let detected { return detected }
        return sample.utf8.allSatisfy { $0 < 128 } ? .english : nil
    }
}

@MainActor @Observable
final class QuickTranslation {
    enum Surface { case panel, page }
    struct Request: Identifiable {
        let id = UUID()
        var surface: Surface
        let text: String
        let source: TranslationLanguage
        let target: TranslationLanguage
    }

    let packages: TranslationPackages
    private let preferences: UserDefaults
    private var work: Task<Void, Never>?
    private(set) var needsPermission = false
    private(set) var runningOffline = false
    private let board: NSPasteboard

    init(pasteboard: NSPasteboard = .general, directory: URL = OfflineTranslation.directory,
         preferences: UserDefaults = VaultPreferences.current) {
        self.preferences = preferences
        packages = TranslationPackages(directory: directory)
        board = pasteboard
    }

    var input = "" { didSet { if oldValue != input { reset() } } }
    var source: TranslationLanguage? { didSet { if oldValue != source { reset() } } }
    var target: TranslationLanguage? { didSet { if oldValue != target { reset() } } }
    private(set) var detected: TranslationLanguage?
    private(set) var request: Request?
    private(set) var output = ""
    private(set) var message = ""
    private(set) var usedOfflineModel = false

    var destination: TranslationLanguage? { target ?? (source ?? detected)?.defaultTarget }
    var hasInput: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func reset() {
        cancel()
        usedOfflineModel = false
        detected = nil
        output = ""
    }

    func clear() {
        reset()
        input = ""
    }

    func readClipboard(translate: Bool = false) {
        let change = board.changeCount
        let types = board.types ?? []
        guard Set(types.map(\.rawValue)).isDisjoint(with: WorkspaceStore.ignoredClipboardTypes) else {
            reset()
            message = "剪贴板内容带有私密或临时标记，请手动输入。"
            return
        }
        guard !types.contains(.fileURL), let text = board.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            reset()
            message = "剪贴板里没有文字，请先复制文字或手动输入。"
            return
        }
        guard text.utf8.count <= WorkspaceStore.clipboardTextLimit, !SensitiveClipboard.matches(text),
              change == board.changeCount else {
            reset()
            message = "剪贴板内容可能敏感、超过 64 KB 或已变化，请检查后手动粘贴。"
            return
        }
        reset()
        input = text
        if translate {
            source = nil
            target = nil
            start(on: .panel)
        }
    }

    func start(on surface: Surface) {
        reset()
        guard hasInput else { message = "请输入要翻译的文字。"; return }
        detected = source ?? TranslationLanguage.detect(input)
        let to = destination ?? .chinese
        guard detected != to else { message = "原文与译文语言相同，请更换语言。"; return }
        guard let detected else { message = "无法识别原文语言，请手动选择。"; return }
        let job = Request(surface: surface, text: input, source: detected, target: to)
        packages.refresh()
        if let pack = TranslationPack.allCases.first(where: { $0.source == detected && $0.target == to }),
           packages.states[pack] == .incomplete {
            message = "此方向的翻译包不完整，请在「安装翻译包」中修复。"
            return
        }
        if let engine = OfflineTranslation(job: job, directory: packages.directory) {
            request = job
            runningOffline = true
            execute(job, engine: engine)
        } else {
            guard !Privacy.privateMode else { message = "隐私模式已禁止在线翻译，请先安装对应翻译包。"; return }
            guard !SensitiveClipboard.matches(input) else { message = "疑似敏感内容，已阻止在线翻译。"; return }
            request = job
            needsPermission = !preferences.bool(forKey: OnlineTranslation.consentKey)
            if !needsPermission { execute(job, engine: nil) }
        }
    }

    func allowOnline(remember: Bool) {
        guard needsPermission, let job = request else { return }
        guard !Privacy.privateMode else { finish(job, error: "隐私模式已禁止在线翻译。"); return }
        if remember { preferences.set(true, forKey: OnlineTranslation.consentKey) }
        needsPermission = false
        execute(job, engine: nil)
    }

    private func execute(_ job: Request, engine: OfflineTranslation?) {
        work = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result: String
                if let engine { result = try await engine.translate(job.text) }
                else { result = try await OnlineTranslation.translate(job) }
                try Task.checkCancellation()
                self?.finish(job, text: result, offline: engine != nil)
            } catch {
                guard !Task.isCancelled else { return }
                let message = engine != nil ? "离线翻译失败，请检查翻译包或分段重试。"
                    : (error as? WorkspaceError)?.localizedDescription ?? "在线翻译失败，请检查网络后重试。"
                self?.finish(job, error: message)
            }
        }
    }

    func expand() {
        if request?.surface == .panel { request?.surface = .page }
    }

    func cancel() {
        work?.cancel()
        work = nil
        runningOffline = false
        needsPermission = false
        request = nil
        message = ""
    }

    func finish(_ job: Request, text: String = "", error: String = "", offline: Bool = false) {
        guard request?.id == job.id else { return }
        cancel()
        usedOfflineModel = offline
        output = text
        message = error
    }

    func swap() {
        guard let from = source ?? detected, let to = destination else { return }
        let result = output
        source = to
        target = from
        if !result.isEmpty { input = result }
    }
}
