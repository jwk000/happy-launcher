import Foundation

/// Optional per-user Argos models, installed separately from the application.
struct OfflineTranslation: Sendable {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/HappyLauncher/Translation/argos-1.9")
    let python: URL
    let model: URL

    init?(job: QuickTranslation.Request, directory: URL = directory) {
        guard let pack = TranslationPack.allCases.first(where: { $0.source == job.source && $0.target == job.target }),
              pack.status(in: directory) == .installed else { return nil }
        python = directory.appendingPathComponent("runtime/bin/python")
        model = pack.folder(in: directory)
    }

    // Keep user text off disk, out of process arguments, and out of command logs.
    func translate(_ text: String) async throws -> String {
        let process = Process()
        process.executableURL = python
        process.arguments = ["-I", "-B", "-c", Self.worker, model.path]
        process.environment = ["LANG": "en_US.UTF-8", "OPENBLAS_NUM_THREADS": "1"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try Task.checkCancellation()
        try process.run()
        return try await withTaskCancellationHandler {
            defer {
                try? writer.close()
                if process.isRunning { process.terminate() }
            }
            try writer.write(contentsOf: Data(text.utf8))
            try writer.close()
            let data = try output.fileHandleForReading.readToEnd()
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0, let data, let result = String(data: data, encoding: .utf8),
                  !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WorkspaceError.message("本机离线模型无法完成翻译，请检查模型或分段重试。")
            }
            return result
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private static let worker = #"""
    import re, sys, ctranslate2, sentencepiece
    path = sys.argv[1]
    lines = sys.stdin.read().split("\n")
    tokenizer = sentencepiece.SentencePieceProcessor(model_file=path + "/sentencepiece.model")
    engine = ctranslate2.Translator(path + "/model", device="cpu", intra_threads=4)
    english = "zh_en" in path.split("/")[-1]
    def translate(line):
        if not line.strip():
            return line
        sentences = re.split(r"(?<=[。！？])|(?<=[.!?])\s+", line.strip())
        sequences = []
        for sentence in sentences:
            tokens = tokenizer.encode(sentence, out_type=str)
            sequences.extend(tokens[i:i+192] for i in range(0, len(tokens), 192))
        results = engine.translate_batch(sequences, beam_size=4, max_batch_size=16, max_decoding_length=512)
        pieces = []
        for result in results:
            tokens = result.hypotheses[0]
            if len(tokens) >= 512:
                raise ValueError("translation too long")
            pieces.append("".join(tokens).replace("▁", " ").strip())
        text = (" " if english else "").join(pieces)
        return text if english else re.sub(r" +([。！？、，])", r"\1", text)
    sys.stdout.write("\n".join(translate(line) for line in lines))
    """#
}
