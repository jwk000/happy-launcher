import AVFoundation
import AppKit

@MainActor
final class VoiceJournal: ObservableObject {
    unowned let planner: DayPlanner
    @Published private(set) var recording = false
    @Published private(set) var requesting = false
    @Published private(set) var seconds = 0
    @Published private(set) var playing: UUID?
    @Published private(set) var pending: VoiceEntry?
    @Published var message = ""
    @Published private(set) var transcribing: UUID?
    private var transcription: Task<Void,Never>?
    func transcribe(_ item: VoiceEntry, using action: @escaping @Sendable (Data) async throws -> String = CodexTranscription.transcribe) {
        guard item.audio,transcribing == nil,planner.writable else { return }
        transcribing = item.id; message = "正在转写录音…"
        let url = audioURL(item.id)
        transcription = Task {
            defer { transcribing = nil; transcription = nil }
            do {
                let bytes = try VaultRecord(url).read()
                let body = try await action(bytes)
                try Task.checkCancellation()
                guard let current = planner.book.voices.first(where: { $0.id == item.id }) else { return }
                if planner.change({ b in
                    if let index = b.voices.firstIndex(where: { $0.id == item.id }) {
                        b.voices[index].text = current.text.isEmpty ? body : current.text + "\n" + body
                    }
                }) { message = "转写结果已追加到本地记录" }
                else { message = "文字保存失败，原录音已保留" }
            } catch is CancellationError { message = "已取消转写" }
            catch { message = error.localizedDescription }
        }
    }
    func cancelTranscription() { transcription?.cancel() }
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var monitor: Task<Void,Never>?
    private var entry: VoiceEntry?
    private var root: URL { planner.model.dataDirectory.appendingPathComponent("voice-journal") }
    init(planner: DayPlanner) { self.planner = planner }
    func audioURL(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString+".m4a") }
    private var pendingAudio: Data?
    func share(_ item: VoiceEntry) {
        do {
            let bytes = try VaultRecord(audioURL(item.id)).read()
            let url = try TemporaryExchange.file(name: item.id.uuidString + ".m4a", bytes: bytes)
            planner.model.handoff.addFiles([url], source: item.title)
        } catch { message = error.localizedDescription }
    }
    func start() {
        guard !requesting,!recording, pending == nil, planner.writable else { return }
        guard !VoiceInput.shared.active,!planner.model.dictation.active,!planner.model.assistant.voice.active else { message = "请先结束语音转写"; return }
        guard Bundle.main.object(forInfoDictionaryKey:"NSMicrophoneUsageDescription") != nil else {
            message = "请在打包的 App 中使用麦克风"; return
        }
        stopPlayback(); requesting = true; message = ""
        Task {
            let ok = await AVCaptureDevice.requestAccess(for:.audio)
            defer { requesting = false }
            guard ok, !VoiceInput.shared.active,!planner.model.dictation.active,!planner.model.assistant.voice.active else { message = "请检查麦克风权限或正在进行的转写"; return }
            let item = VoiceEntry(title:"语音 · " + Date().formatted(date:.abbreviated,time:.shortened),text:"",audio:true)
            do {
                let scratch = try TemporaryExchange.folder().appendingPathComponent(item.id.uuidString + ".m4a")
                let writer = try AVAudioRecorder(url:scratch,settings:[
                    AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1,AVEncoderBitRateKey:96000
                ])
                guard writer.record() else { throw WorkspaceError.message("录音启动失败，请检查输入设备。") }
                recorder = writer; entry = item; recording = true; seconds = 0
                monitor = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for:.milliseconds(250))
                        guard let self, !Task.isCancelled, recording else { return }
                        seconds = max(seconds,Int(writer.currentTime))
                        if !writer.isRecording || seconds >= 1800 { stop(save:true); return }
                    }
                }
            } catch { try? FileManager.default.removeItem(at:audioURL(item.id)); message = error.localizedDescription }
        }
    }
    func stop(save: Bool) {
        guard var item = entry, let url = recorder?.url else { return }
        monitor?.cancel(); recorder?.stop(); recorder = nil; entry = nil; recording = false
        defer { try? FileManager.default.removeItem(at: url) }
        guard save else { try? FileManager.default.removeItem(at:url); message = "已取消"; return }
        do {
            let bytes = try Data(contentsOf: url)
            let check = try AVAudioPlayer(data: bytes)
            pendingAudio = bytes
            item.seconds = max(1,Int(check.duration.rounded()))
            pending = item; retry()
        } catch {
            message = "录音未能完成，无法读取音频。"
        }
    }
    func retry() {
        guard let item = pending else { return }
        do {
            guard let pendingAudio else { return }
            try VaultRecord(audioURL(item.id)).write(pendingAudio)
            if planner.change({ $0.voices.insert(item,at:0) }) {
                self.pendingAudio = nil; pending = nil; message = "已加密保存录音"
            } else { message = "记录未写入，请重试保存" }
        } catch { message = "录音未保存，请重试。" }
    }
    func stopPlayback() {
        guard !recording else { return }
        monitor?.cancel(); player?.stop(); player = nil; playing = nil
    }
    func play(_ id: UUID) {
        guard !recording else { return }
        let same = playing == id
        stopPlayback()
        if same { return }
        do {
            let audio = try AVAudioPlayer(data: VaultRecord(audioURL(id)).read())
            guard audio.play() else { throw WorkspaceError.message("无法播放这条录音。") }
            player = audio; playing = id; message = ""
            monitor = Task { [weak self] in
                while audio.isPlaying && !Task.isCancelled { try? await Task.sleep(for:.milliseconds(250)) }
                if !Task.isCancelled { self?.playing = nil }
            }
        } catch { message = error.localizedDescription }
    }
    func importText(_ text: String) {
        guard !text.isEmpty else { return }
        let entry = VoiceEntry(title:String(text.prefix(28).prefix(while:{ !$0.isNewline })),text:text)
        if planner.change({ $0.voices.insert(entry,at:0) }) { message = "已保存转写文字" }
    }
    func remove(_ item: VoiceEntry) {
        if transcribing == item.id { cancelTranscription() }
        if playing == item.id { stopPlayback() }
        if planner.change({ b in
            b.voices.removeAll { $0.id == item.id }
            for i in b.plans.indices where b.plans[i].voice == item.id.uuidString { b.plans[i].voice = nil }
        }), item.audio {
            do { try VaultRecord(audioURL(item.id)).remove() }
            catch { message = "记录已移除，音频清理失败 · \(error.localizedDescription)" }
        }
    }
}
