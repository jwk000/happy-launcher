import AVFoundation
import Accelerate

/// The audio tap and the stop button can run on different threads. Serialize
/// conversion and file finalization so a late buffer cannot reopen the file.
final class DictationRecorder: @unchecked Sendable {
    typealias Preview = @Sendable (AVAudioPCMBuffer) -> Void
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let preview: Preview
    private var file: AVAudioFile?
    private var closed = false
    private var pendingInput: AVAudioPCMBuffer?
    private var frames: Int64 = 0
    private var level: Float = 0
    private var failed = false

    init(input: AVAudioFormat, url: URL?, preview: @escaping Preview) throws {
        guard input.sampleRate > 0, input.channelCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: format) else {
            throw WorkspaceError.message("无法使用当前麦克风，请检查系统声音设置中的输入设备。")
        }
        self.converter = converter
        self.preview = preview
        guard let url else { return }
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000
        ], commonFormat: format.commonFormat, interleaved: false)
    }

    func install(on input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [self] buffer, _ in
            append(buffer)
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed, !failed, buffer.frameLength > 0 else { return }
            let format = converter.outputFormat
            let capacity = ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
            guard buffer.format == converter.inputFormat,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
                failed = true
                return
            }
            // convert requests data synchronously while the tap holds the lock.
            pendingInput = buffer
            defer { pendingInput = nil }
            var error: NSError?
            let status = converter.convert(to: pcm, error: &error) { [self] _, state in
                guard let input = pendingInput else { state.pointee = .noDataNow; return nil }
                pendingInput = nil
                state.pointee = .haveData
                return input
            }
            guard status != .error else { failed = true; return }
            guard pcm.frameLength > 0 else { return }
            do { try file?.write(from: pcm) } catch { failed = true; return }
            frames += Int64(pcm.frameLength)
            if let samples = buffer.floatChannelData?[0] {
                var power: Float = 0
                vDSP_rmsqv(samples, vDSP_Stride(buffer.stride), &power, vDSP_Length(buffer.frameLength))
                level = max(0, min(1, (20 * log10(max(power, 0.00001)) + 55) / 55))
            }
            preview(pcm)
        }
    }

    var metrics: (duration: Double, level: Float, failed: Bool) {
        lock.withLock { (Double(frames) / converter.outputFormat.sampleRate, level, failed) }
    }

    func close() {
        lock.withLock { closed = true; file = nil }
    }
}
