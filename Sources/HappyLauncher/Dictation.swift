import AppKit
import AVFoundation
import Speech

@MainActor
final class Dictation: ObservableObject {
    enum Phase: Equatable {
        case ready, authorizing, recording, awaitingUpload, transcribing, finished, denied, failed(String)
    }

    @Published private(set) var phase = Phase.ready { didSet { onPhase?(phase) } }
    @Published private(set) var seconds = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var text = ""
    @Published private(set) var copied = false
    @Published private(set) var pasteOutcome = DictationPaste.Outcome.manual
    let autoPaste: DictationPaste
    @Published private(set) var draft = "" { didSet { onDraft?(draft) } }
    @Published private(set) var previewAvailable = false
    private var engine: AVAudioEngine?
    private var recorder: DictationRecorder?
    private var previewTask: Task<Void, Never>?
    private var finishPreview: (() -> Void)?
    private var previewID: UUID?
    private var directory: URL?
    private var work: Task<Void, Never>?
    private var pendingAudio: Data?
    private let transcribe: @Sendable (Data) async throws -> String
    private let pasteboard: NSPasteboard
    private static let limit: TimeInterval = 300

    init(pasteboard: NSPasteboard = .general, autoPaste: DictationPaste = DictationPaste(),
         transcribe: @escaping @Sendable (Data) async throws -> String = CodexTranscription.transcribe) {
        self.pasteboard = pasteboard
        self.autoPaste = autoPaste
        self.transcribe = transcribe
    }

    var inlineInput = false
    var onDraft: ((String) -> Void)?
    var onPhase: ((Phase) -> Void)?
    var commandMode = false
    var localOnly = false
    var onCommand: ((String) -> Void)?
    var microphoneBusy: (() -> Bool)?
    var canRetry: Bool { if case .failed = phase { return pendingAudio != nil }; return false }
    var localSession: Bool { phase == .ready ? Privacy.useLocal : localOnly }

    func toggle() {
        switch phase {
        case .recording: finishRecording()
        case .authorizing, .awaitingUpload, .transcribing: break
        default: start()
        }
    }

    private func start() {
        if microphoneBusy?() == true { phase = .failed("麦克风正在使用，请先结束其他录音。"); return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            phase = .failed("请启动打包后的 HappyLauncher.app 以使用麦克风。")
            return
        }
        cancel()
        if !commandMode && !inlineInput {
            localOnly = Privacy.useLocal
            if Privacy.autoCopy { autoPaste.prepare() }
        }
        if !localOnly {
            do { try Privacy.check(.audio) }
            catch { phase = .failed(error.localizedDescription); return }
        }
        phase = .authorizing
        work = Task {
            if localOnly {
                guard await LiveSpeechSupport.installed() else {
                    if !Task.isCancelled { phase = .failed("本机识别需要 macOS 26 和普通话模型。未上传录音，可在「隐私与安全」查看选项。") }
                    return
                }
                guard !Task.isCancelled else { return }
            }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard !Task.isCancelled else { return }
            guard granted else { phase = .denied; return }
            do {
                try beginRecording()
                let started = ContinuousClock.now
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(80))
                    guard let recorder else { return }
                    let metrics = recorder.metrics
                    guard engine?.isRunning == true, !metrics.failed else {
                        recordingFailed("录音中断，请检查麦克风后重新录音。")
                        return
                    }
                    seconds = Int(metrics.duration)
                    level = metrics.level
                    if metrics.duration >= (commandMode ? 60 : Self.limit) || started.duration(to: .now) >= .seconds(commandMode ? 60 : Self.limit) {
                        finishRecording()
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                recordingFailed(error.localizedDescription)
            }
        }
    }

    private func beginRecording() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HappyDictation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        directory = folder
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw WorkspaceError.message("没有可用的麦克风，请检查系统声音设置中的输入设备。")
        }
        let recording = try DictationRecorder(input: input.outputFormat(forBus: 0),
                                              url: localOnly ? nil : folder.appendingPathComponent("voice.m4a"), preview: startPreview())
        recording.install(on: input)
        self.engine = engine
        recorder = recording
        try engine.start()
        phase = .recording
    }

    private func startPreview() -> DictationRecorder.Preview {
        guard #available(macOS 26.0, *) else { return { _ in } }
        let id = UUID()
        previewID = id
        previewAvailable = true
        let (stream, source) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(150))
        finishPreview = { source.finish() }
        previewTask = Task { [weak self] in
            defer { source.finish() }
            do {
                try await LiveDictation.run(stream) { [weak self] text in
                    guard let self, previewID == id else { return }
                    draft = text
                }
            } catch {
                guard let self, previewID == id else { return }
                previewAvailable = false
            }
        }
        return { buffer in source.yield(AnalyzerInput(buffer: buffer)) }
    }

    private func cancelPreview() {
        previewID = nil
        finishPreview?()
        finishPreview = nil
        previewTask?.cancel()
        previewTask = nil
        previewAvailable = false
    }

    private func finishRecording() {
        guard let recorder, let directory else { return }
        work?.cancel()
        stopCapture()
        defer { removeDirectory() }
        let metrics = recorder.metrics
        guard !metrics.failed, metrics.duration >= 0.25 else {
            cancelPreview()
            phase = .failed(metrics.failed ? "无法保存录音，请重试。" : "录音过短，请再试一次。")
            return
        }
        if localOnly {
            phase = .transcribing
            let finalize = previewTask
            work = Task {
                await finalize?.value
                guard !Task.isCancelled else { return }
                let value = draft.trimmingCharacters(in:.whitespacesAndNewlines)
                cancelPreview()
                if value.isEmpty { phase = .failed("没有听到可识别的普通话，请重试或改用文字。") }
                else { accept(value) }
            }
            return
        }
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("voice.m4a"))
            guard !data.isEmpty else { throw WorkspaceError.message("录音为空，请检查麦克风。") }
            submit(data)
        } catch {
            phase = .failed("无法读取录音，请重新录音。")
        }
    }

    private func recordingFailed(_ message: String) {
        stopCapture()
        cancelPreview()
        removeDirectory()
        phase = .failed(message)
    }

    private func stopCapture() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        recorder?.close()
        recorder = nil
        finishPreview?()
        finishPreview = nil
    }

    private func removeDirectory() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    func submit(_ audio: Data) {
        guard !localOnly else { return }
        // These two modes ask explicitly before each recording.
        if inlineInput || commandMode { sendAuthorized(audio); return }
        requestUpload(audio)
    }

    private func requestUpload(_ audio: Data) {
        work?.cancel()
        pendingAudio = audio
        phase = .awaitingUpload
    }

    func confirmUpload() {
        guard phase == .awaitingUpload, let pendingAudio else { return }
        sendAuthorized(pendingAudio)
    }

    func retry() {
        if canRetry, let pendingAudio { requestUpload(pendingAudio) }
    }

    private func sendAuthorized(_ audio: Data) {
        work?.cancel()
        copied = false
        pendingAudio = audio
        phase = .transcribing
        work = Task {
            do {
                try Task.checkCancellation()
                try Privacy.check(.audio)
                let result = try await transcribe(audio)
                try Task.checkCancellation()
                accept(result)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func accept(_ result: String) {
        pendingAudio = nil
        cancelPreview()
        draft = ""
        text = result
        if inlineInput { phase = .finished; return }
        if commandMode { phase = .finished; onCommand?(result); return }
        guard Privacy.autoCopy else { autoPaste.reset(); phase = .finished; return }
        copy()
        if copied { pasteOutcome = autoPaste.finish(pasteboard: pasteboard, text: result) }
        else { autoPaste.reset() }
        phase = .finished
    }

    func copy() {
        pasteOutcome = .manual
        let text = self.text.isEmpty ? draft : self.text
        let item = NSPasteboardItem()
        guard !text.isEmpty, item.setString(text, forType: .string),
              item.setString("1", forType: WorkspaceStore.ownCopyType) else { copied = false; return }
        pasteboard.clearContents()
        copied = pasteboard.writeObjects([item])
    }

    func cancel() {
        autoPaste.reset()
        pasteOutcome = .manual
        work?.cancel()
        work = nil
        stopCapture()
        cancelPreview()
        removeDirectory()
        draft = ""
        pendingAudio = nil
        level = 0
        seconds = 0
        text = ""
        copied = false
        phase = .ready
    }
}
