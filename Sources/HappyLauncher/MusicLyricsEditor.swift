import SwiftUI

struct MusicLyricsEditor: View {
    let player: MusicPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error = ""
    @State private var track: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("校对歌词").font(.title2.bold())
            Text("可直接修改 LRC 时间和文字。也可以粘贴纯文本，每句一行，播放到每句开头时点「标记下一句」。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VoiceTextEditor(text: $text).font(.system(size: 15, design: .monospaced))
                .padding(8).scrollContentBackground(.hidden).background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                MusicButton(title: "播放 / 暂停", icon: player.audio.playing ? "pause.fill" : "play.fill") { player.toggle() }
                Text(musicTime(player.audio.position)).monospacedDigit()
                MusicProgress(player: player)
                Button("标记下一句") { mark() }.keyboardShortcut(.return, modifiers: .command)
            }
            HStack {
                Text("整首歌词").foregroundStyle(.secondary)
                Button("提前 0.2 秒") { shift(-0.2) }
                Button("延后 0.2 秒") { shift(0.2) }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Text("应用后可在播放器中保存为 LRC 或 SRT。").foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") {
                    do {
                        guard !hasUntimed else { error = "还有未标记时间的歌词。"; return }
                        player.edit(try MusicLyrics.parse(text))
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(LauncherActionStyle())
            }
        }.padding(24).frame(width: 600, height: 500)
        .onAppear {
            player.editing = true
            track = player.current
            text = player.lyrics.render(.lrc, duration: player.audio.duration)
        }
        .onDisappear { player.editing = false }
        .onChange(of: player.current) { _, url in if url != track { dismiss() } }
    }

    private func untimed(_ row: String) -> Bool {
        let value = row.trimmingCharacters(in: .whitespaces)
        return !value.isEmpty && !value.hasPrefix("[")
    }

    private var hasUntimed: Bool { text.components(separatedBy: "\n").contains(where: untimed) }

    private func shift(_ amount: Double) {
        guard !hasUntimed else { error = "请先为每句歌词标记时间。"; return }
        do {
            var value = try MusicLyrics.parse(text)
            for i in value.lines.indices {
                value.lines[i].start = max(0, value.lines[i].start + amount)
            }
            text = value.render(.lrc, duration: player.audio.duration)
            error = ""
        } catch { self.error = error.localizedDescription }
    }

    private func mark() {
        var rows = text.components(separatedBy: "\n")
        guard let index = rows.firstIndex(where: untimed) else { error = "没有待标记的歌词。"; return }
        rows[index] = MusicLyrics.stamp(player.audio.position, .lrc) + rows[index]
        text = rows.joined(separator: "\n")
        error = ""
    }
}
