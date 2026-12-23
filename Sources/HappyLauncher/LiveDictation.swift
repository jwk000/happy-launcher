import Speech

struct DictationDraft {
    private var confirmed = ""

    mutating func update(_ segment: String, final: Bool) -> String {
        // Each hypothesis replaces the unconfirmed tail, including punctuation.
        let text = confirmed + segment.replacingOccurrences(of: #" +([，。！？、；：])"#, with: "$1", options: .regularExpression)
        if final { confirmed = text }
        return text
    }
}

enum LiveSpeechSupport {
    static func installed() async -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        return await LiveDictation.locale() != nil
    }
}

@available(macOS 26.0, *)
enum LiveDictation {
    static func locale() async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        return await SpeechTranscriber.installedLocales.first { $0.identifier == "zh_CN" || $0.identifier == "zh-CN" }
    }

    static func run(_ stream: AsyncStream<AnalyzerInput>,
                    update: @escaping @MainActor @Sendable (String) -> Void) async throws {
        guard let locale = await locale()
        else { throw WorkspaceError.message("未安装普通话识别模型") }
        try Task.checkCancellation()
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = Task {
            var draft = DictationDraft()
            for try await result in transcriber.results {
                try Task.checkCancellation()
                await update(draft.update(String(result.text.characters), final: result.isFinal))
            }
        }
        do {
            _ = try await analyzer.analyzeSequence(stream)
            try Task.checkCancellation()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await results.value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}
