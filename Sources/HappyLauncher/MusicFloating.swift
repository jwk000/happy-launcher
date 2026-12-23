import SwiftUI

struct FloatingMusicView: View {
    let windows: MusicWindows
    let player: MusicPlayer
    @State private var hovering = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @VaultSetting("music.panelOpacity") private var opacity = 0.95
    @VaultSetting("music.lyricSize") private var fontSize = 19.0

    var body: some View {
        let compact = windows.compact
        let controls = hovering && !windows.locked
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { windows.restore() } label: {
                    MusicCover(player: player).frame(width: 42, height: 42)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain).help("返回完整播放器")
                VStack(alignment: .leading, spacing: 4) {
                    Text(compact && !controls ? player.currentText : player.title)
                        .font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        .help(player.title)
                    HStack(spacing: 6) {
                        if windows.locked { Image(systemName: "lock.fill") }
                        Text(musicTime(player.audio.position) + " / " + musicTime(player.audio.duration)).monospacedDigit()
                        if !player.artist.isEmpty && !(controls && compact) { Text("·  " + player.artist).lineLimit(1) }
                    }.font(.system(size: 11)).foregroundStyle(Color.primary.opacity(0.72))
                }.frame(maxWidth: .infinity, alignment: .leading).overlay(MusicDragArea().help(player.title + " · 拖动窗口"))
                if controls {
                    MusicTransport(player: player, small: true)
                    MusicButton(title: compact ? "展开双行歌词" : "收起为迷你条",
                                icon: compact ? "chevron.down" : "chevron.up", size: 11) { windows.toggleSize() }
                    options
                    MusicButton(title: "隐藏悬浮窗，继续播放", icon: "xmark", size: 11) { windows.toggleFloating() }
                } else {
                    HStack(alignment: .center, spacing: 2) {
                        ForEach(0..<16, id: \.self) { i in
                            Capsule().fill(Color.launcherAccent).frame(width: 2, height: 3 + 24 * CGFloat(player.audio.levels[i * 3]))
                        }
                    }.overlay(MusicDragArea())
                }
            }.frame(height: 48)
            if !compact {
                VStack(spacing: 5) {
                    Text(player.line == nil ? (player.current == nil ? "点击封面打开播放器" : "♪") : player.currentText)
                        .font(.system(size: fontSize, weight: .semibold)).foregroundStyle(Color.launcherAccent)
                    Text(player.nextText.isEmpty ? " " : player.nextText)
                        .font(.system(size: fontSize * 0.78)).foregroundStyle(Color.primary.opacity(0.72))
                }
                .lineLimit(1).minimumScaleFactor(0.68)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(MusicDragArea())
            }
            MusicProgress(player: player, slim: true)
        }
        .padding(.horizontal, 15).padding(.vertical, 9)
        .frame(width: compact ? 368 : 456, height: compact ? 76 : 148)
        .foregroundStyle(.primary)
        .background(LauncherBackdrop().opacity(reduceTransparency ? 1 : opacity))
        .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(Color.launcherLine))
        .onHover { hovering = $0 }
    }

    private var options: some View {
        Menu {
            Button("返回完整播放器") { windows.restore() }
            Button(windows.compact ? "展开双行歌词" : "收起为迷你条") { windows.toggleSize() }
            Button(windows.pinned ? "取消置顶" : "窗口置顶") { windows.togglePinned() }
            Button("锁定并穿透点击（从菜单栏解锁）") { windows.lock(true) }
            Menu("窗口不透明度") {
                ForEach([65, 80, 95, 100], id: \.self) { percent in
                    Button("\(percent)%") { opacity = Double(percent) / 100 }
                }
            }
            Menu("歌词字号") {
                ForEach([16, 19, 22, 25], id: \.self) { size in
                    Button("\(size) pt") { fontSize = Double(size) }
                }
            }
            Divider()
            Menu("播放列表 · \(player.queue.count)") {
                ForEach(player.queue, id: \.self) { url in
                    Button((url == player.current ? "✓  " : "") + url.lastPathComponent) { player.select(url) }
                }
            }
            Menu("播放音量") {
                ForEach([0, 25, 50, 75, 100], id: \.self) { value in
                    Button("\(value)%") { player.audio.volume = Float(value) / 100 }
                }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)).frame(width: 22, height: 28) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("悬浮窗设置")
    }
}
