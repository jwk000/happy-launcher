import AppKit
import AVFoundation
import Observation
import UniformTypeIdentifiers

@MainActor @Observable
final class MusicPlayer {
    static let extensions = ["mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "caf"]
    enum Mode: String, CaseIterable {
        case order = "顺序播放", loop = "列表循环", one = "单曲循环", shuffle = "随机播放"
        var icon: String {
            switch self {
            case .order: "arrow.right"
            case .loop: "repeat"
            case .one: "repeat.1"
            case .shuffle: "shuffle"
            }
        }
    }

    @ObservationIgnored lazy var audio: MusicAudio = {
        let audio = MusicAudio()
        audio.finished = { [weak self] in
            guard let self, !self.editing, self.generation == nil else { return }
            self.step(1, automatic: true)
        }
        return audio
    }()
    var editing = false
    private(set) var queue = [URL]()
    private(set) var current: URL?
    private(set) var title = "音乐播放器"
    private(set) var artist = ""
    private(set) var artwork: NSImage?
    private(set) var lyrics = MusicLyrics(lines: [])
    private(set) var generation: String?
    private(set) var dirty = false
    private var drafts = [URL: MusicLyrics]()
    private var lyricFiles = [URL: URL]()
    private var recognition: Task<Void, Never>?
    private var metadata: Task<Void, Never>?
    var mode = Mode.order
    var notice = ""
    var index: Int? { current.flatMap { queue.firstIndex(of: $0) } }
    var line: Int? { lyrics.index(at: audio.position) }
    var currentText: String { line.map { lyrics.lines[$0].text } ?? title }
    var nextText: String {
        let start = line.map { $0 + 1 } ?? 0
        return lyrics.lines.dropFirst(start).first(where: { !$0.text.isEmpty && $0.start > audio.position })?.text ?? artist
    }

    func open(_ urls: [URL], append: Bool = false) {
        let tracks = urls.filter { $0.isFileURL && Self.extensions.contains($0.pathExtension.lowercased()) }
        if tracks.isEmpty {
            if let lyric = urls.first(where: { MusicLyrics.Format(rawValue: $0.pathExtension.lowercased()) != nil }), current != nil {
                loadLyrics(lyric)
            } else { notice = "请打开 MP3、M4A、AAC、WAV、AIFF、FLAC 或 CAF 音频。" }
            return
        }
        var list = append ? queue : []
        var seen = Set(list)
        list += tracks.filter { seen.insert($0).inserted }
        if append && current != nil { queue = list; return }
        for url in list {
            guard select(url) else { continue }
            queue = list
            if tracks.count == 1, let lyric = urls.first(where: { MusicLyrics.Format(rawValue: $0.pathExtension.lowercased()) != nil }) {
                loadLyrics(lyric)
            }
            return
        }
    }

    @discardableResult
    func select(_ url: URL) -> Bool {
        do { try audio.load(url) }
        catch { notice = "无法播放 \(url.lastPathComponent) · \(error.localizedDescription)"; return false }
        cancelGeneration()
        metadata?.cancel()
        current = url
        title = url.deletingPathExtension().lastPathComponent
        artist = ""
        artwork = nil
        notice = ""
        lyrics = drafts[url] ?? MusicLyrics(lines: [])
        dirty = drafts[url] != nil
        if !dirty, let saved = lyricFiles[url] { loadLyrics(saved) }
        if lyrics.lines.isEmpty {
            for ext in ["lrc", "srt", "LRC", "SRT"] {
                let path = url.deletingPathExtension().appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: path.path) {
                    loadLyrics(path)
                    if !lyrics.lines.isEmpty { break }
                }
            }
        }
        metadata = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let items = try? await asset.load(.commonMetadata) else { return }
            func item(_ key: AVMetadataKey) -> AVMetadataItem? {
                AVMetadataItem.metadataItems(from: items, withKey: key, keySpace: .common).first
            }
            let name = try? await item(.commonKeyTitle)?.load(.stringValue)
            let artist = try? await item(.commonKeyArtist)?.load(.stringValue)
            let data = try? await item(.commonKeyArtwork)?.load(.dataValue)
            guard !Task.isCancelled, let self else { return }
            if let name, !name.isEmpty { self.title = name }
            self.artist = artist ?? ""
            self.artwork = data.flatMap { NSImage(data: $0) }
        }
        toggle()
        return true
    }

    func step(_ direction: Int, automatic: Bool = false) {
        guard let index else { return }
        if automatic && mode == .order && index == queue.count - 1 { return }
        if automatic && mode == .one { toggle(); return }
        let next = mode == .shuffle && queue.count > 1 && direction > 0
            ? (index + Int.random(in: 1..<queue.count)) % queue.count
            : (index + direction + queue.count) % queue.count
        select(queue[next])
    }

    func remove(_ url: URL) {
        if url != current { queue.removeAll { $0 == url } }
    }

    func toggle() {
        if current == nil { choose(); return }
        if audio.playing { audio.pause() }
        else {
            do { try audio.play() }
            catch { notice = "无法启动音频输出 · \(error.localizedDescription)" }
        }
    }

    func seek(_ time: Double) {
        do { try audio.seek(time) } catch { notice = error.localizedDescription }
    }

    func choose(lyricsOnly: Bool = false, append: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = lyricsOnly ? "加载歌词" : (append ? "添加到播放列表" : "打开音频")
        panel.allowedContentTypes = (lyricsOnly ? ["lrc", "srt"] : Self.extensions).compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = !lyricsOnly
        guard panel.runModal() == .OK else { return }
        if lyricsOnly, let url = panel.url { loadLyrics(url) } else { open(panel.urls, append: append) }
    }

    func loadLyrics(_ url: URL) {
        guard let current else { return }
        do {
            let parsed = try MusicLyrics.read(url)
            cancelGeneration()
            lyrics = parsed
            lyricFiles[current] = url
            dirty = false
            drafts[current] = nil
            notice = ""
        } catch { notice = error.localizedDescription }
    }

    func edit(_ value: MusicLyrics) {
        guard let current else { return }
        cancelGeneration()
        lyrics = value
        drafts[current] = value
        dirty = true
        notice = ""
    }

    func save(_ format: MusicLyrics.Format) {
        guard let track = current else { return }
        let panel = NSSavePanel()
        panel.directoryURL = track.deletingLastPathComponent()
        panel.nameFieldStringValue = track.deletingPathExtension().lastPathComponent + "." + format.rawValue
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue)!]
        panel.isExtensionHidden = false
        let snapshot = lyrics
        let text = snapshot.render(format, duration: audio.duration)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            lyricFiles[track] = url
            if snapshot == drafts[track] { drafts[track] = nil }
            if current == track && snapshot == lyrics {
                dirty = false
                notice = "已保存 \(url.lastPathComponent)"
            }
        } catch { notice = error.localizedDescription }
    }

    func generate(_ language: String) {
        guard let url = current else { return }
        guard #available(macOS 26.0, *) else { notice = "本机识别需要 macOS 26，可加载歌词或手动打轴。"; return }
        cancelGeneration()
        notice = ""
        generation = "正在检查系统语言模型…"
        recognition = Task { [weak self] in
            do {
                let result = try await MusicTranscription.generate(url: url, language: language) { [weak self] status in
                    if !Task.isCancelled { self?.generation = status }
                }
                guard !Task.isCancelled else { return }
                self?.edit(result)
                self?.notice = "已生成 \(result.lines.count) 句，请校对后保存。"
            } catch {
                guard !Task.isCancelled else { return }
                self?.generation = nil
                self?.notice = "识别失败 · \(error.localizedDescription)"
            }
        }
    }

    func cancelGeneration() {
        recognition?.cancel()
        recognition = nil
        generation = nil
    }
}
