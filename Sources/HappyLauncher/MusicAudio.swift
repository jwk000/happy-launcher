import Accelerate
import AVFoundation
import Observation

/// The tap copies a single block. Transform it at display rate, outside the audio callback.
final class MusicSpectrum: @unchecked Sendable {
    static let count = 48
    private static let size = 2048
    private let lock = NSLock()
    private var latest = [Float]()
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
    private let transform = try? vDSP.DiscreteFourierTransform(count: size, direction: .forward,
                                                              transformType: .complexComplex, ofType: Float.self)

    func capture(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, lock.try() else { return }
        defer { lock.unlock() }
        let count = min(Self.size, Int(buffer.frameLength))
        latest = Array(UnsafeBufferPointer(start: channels[0], count: count))
        if buffer.format.channelCount > 1 {
            for i in 0..<count { latest[i] = (latest[i] + channels[1][i]) * 0.5 }
        }
    }

    @MainActor func levels(sampleRate: Double) -> [Float] {
        var samples = lock.withLock { latest }
        guard !samples.isEmpty, let transform else { return Array(repeating: 0, count: Self.count) }
        let n = Self.size
        samples.append(contentsOf: repeatElement(0, count: n - samples.count))
        let fft = transform.transform(real: vDSP.multiply(window, samples), imaginary: Array(repeating: 0, count: n))
        let power = vDSP.add(vDSP.square(fft.real), vDSP.square(fft.imaginary))
        let maxBin = min(Double(n / 2), 16000 * Double(n) / sampleRate)
        var low = 1
        return (1...Self.count).map { i in
            let high = min(n / 2, max(low + 1, Int(pow(maxBin, Double(i) / Double(Self.count)))))
            let peak = power[low..<high].max() ?? 0
            low = high
            return min(1, max(0, (10 * log10f(peak + 0.00001) + 18) / 65))
        }
    }
}

@MainActor @Observable
final class MusicAudio {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var file: AVAudioFile?
    private var token = UUID()
    private var clock: Task<Void, Never>?
    private let spectrum = MusicSpectrum()
    private(set) var levels = Array(repeating: Float(0), count: MusicSpectrum.count)
    private(set) var duration = 0.0
    private(set) var position = 0.0
    private(set) var playing = false
    var volume: Float = 0.75 { didSet { node.volume = volume } }
    var finished: (() -> Void)?

    init() {
        engine.attach(node)
        node.volume = volume
        let meter = spectrum
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable buffer, _ in
            meter.capture(buffer)
        }
    }

    func load(_ url: URL) throws {
        let input = try AVAudioFile(forReading: url)
        let format = input.processingFormat
        guard input.length > 0, input.length <= UInt32.max, format.sampleRate > 0 else {
            throw WorkspaceError.message("音频为空或超出可播放长度。")
        }
        pause()
        engine.stop()
        engine.connect(node, to: engine.mainMixerNode, format: format)
        file = input
        duration = Double(input.length) / format.sampleRate
        position = 0
    }

    func pause() {
        token = UUID()
        clock?.cancel()
        node.stop()
        engine.pause()
        playing = false
        levels = Array(repeating: 0, count: MusicSpectrum.count)
    }

    func seek(_ target: Double) throws {
        let resume = playing
        pause()
        position = max(0, min(duration, target))
        if resume { try play() }
    }

    func play() throws {
        guard let file, !playing else { return }
        if position >= duration { position = 0 }
        let rate = file.processingFormat.sampleRate
        let start = min(file.length - 1, AVAudioFramePosition(position * rate))
        let id = UUID()
        token = id
        try engine.start()
        node.scheduleSegment(file, startingFrame: start, frameCount: AVAudioFrameCount(file.length - start),
                             at: nil, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.token == id else { return }
                self.pause()
                self.position = self.duration
                self.finished?()
            }
        }
        node.play()
        playing = true
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard let self, self.token == id else { return }
                guard engine.isRunning else { pause(); return }
                if let time = node.lastRenderTime, let elapsed = node.playerTime(forNodeTime: time) {
                    position = min(duration, Double(start) / rate + max(0, Double(elapsed.sampleTime) / elapsed.sampleRate))
                }
                let next = spectrum.levels(sampleRate: engine.mainMixerNode.outputFormat(forBus: 0).sampleRate)
                levels = zip(levels, next).map { max($0 * 0.85, $1) }
            }
        }
    }
}
