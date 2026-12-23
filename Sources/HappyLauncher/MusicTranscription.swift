import AVFoundation
import Speech

@available(macOS 26.0, *)
enum MusicTranscription {
    static func generate(url: URL, language: String, status: @escaping @MainActor @Sendable (String) -> Void) async throws -> MusicLyrics {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))
        else { throw WorkspaceError.message("这台 Mac 暂不支持所选语言的本机转写。") }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            await status("正在下载系统语言模型…")
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()
        await status("正在本机识别人声…")
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            var lines = [LyricLine]()
            for try await result in transcriber.results where result.isFinal {
                try Task.checkCancellation()
                var phrase = ""
                var start = result.range.start.seconds
                var end = start
                func flush() {
                    let text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { lines.append(LyricLine(start: start, end: max(end, start + 0.1), text: text)) }
                    phrase = ""
                }
                for run in result.text.runs {
                    let token = String(result.text[run.range].characters)
                    if let range = run.audioTimeRange, range.start.seconds.isFinite, range.end.seconds.isFinite {
                        let time = range.start.seconds
                        if time - end > 0.7 || time - start > 5 || phrase.count >= 32 { flush() }
                        if phrase.isEmpty { start = max(0, time) }
                        end = range.end.seconds
                    }
                    phrase += token
                    if token.last.map({ "。！？!?，,\n".contains($0) }) == true { flush() }
                }
                if end <= start { end = result.range.end.seconds }
                flush()
                if duration > 0 { await status("正在本机识别人声 · \(Int(min(1, end / duration) * 100))%") }
            }
            try Task.checkCancellation()
            guard !lines.isEmpty else { throw WorkspaceError.message("未识别到人声，请检查语言或手动加载歌词。") }
            return MusicLyrics(lines: lines)
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
