import SwiftUI

struct MusicPlayerView: View {
    let windows: MusicWindows
    let player: MusicPlayer
    var embedded = false
    @State private var queueVisible = false
    @State private var editing = false
    @State private var targeted = false
    @State private var previousVolume: Float = 0.75

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.top, embedded ? 24 : 14).padding(.horizontal, embedded ? 24 : 30)
            HStack(spacing: 30) {
                VStack(spacing: 10) {
                    MusicDisc(player: player).aspectRatio(1, contentMode: .fit)
                    Text(player.title).font(.system(size: 23, weight: .bold)).lineLimit(1).truncationMode(.middle)
                        .help(player.current?.path ?? "")
                    Text([player.artist, player.current?.pathExtension.uppercased() ?? "本地音频"].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                        .font(.system(size: 14)).foregroundStyle(Color.primary.opacity(0.72)).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                Group {
                    if player.current == nil { emptyState }
                    else if player.lyrics.lines.isEmpty { noLyrics }
                    else { MusicScrollingLyrics(player: player) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(.horizontal, 36).padding(.vertical, 12)
            if let status = player.generation {
                HStack { ProgressView().controlSize(.small); Text(status); Button("取消") { player.cancelGeneration() } }
                    .padding(.bottom, 6)
            } else if !player.notice.isEmpty {
                HStack {
                    Text(player.notice).lineLimit(2).textSelection(.enabled)
                    MusicButton(title: "关闭提示", icon: "xmark", size: 11) { player.notice = "" }
                }.padding(.horizontal, 24)
            }
            footer.padding(.horizontal, 38).padding(.bottom, 24)
        }
        .foregroundStyle(.primary)
        .frame(minWidth: 800, minHeight: 530)
        .background { if !embedded { LauncherBackdrop().ignoresSafeArea() } }
        .overlay {
            if targeted { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.launcherAccent, lineWidth: 3) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty else { return false }
            player.open(urls)
            return true
        } isTargeted: { targeted = $0 }
        .focusable().focusEffectDisabled()
        .onKeyPress(.space) { player.toggle(); return .handled }
        .onKeyPress(.leftArrow) { player.seek(player.audio.position - 5); return .handled }
        .onKeyPress(.rightArrow) { player.seek(player.audio.position + 5); return .handled }
        .sheet(isPresented: $editing) { MusicLyricsEditor(player: player).launcherPresentation() }
    }

    private var header: some View {
        HStack(spacing: 16) {
            LauncherHeading(title: "音乐播放器", icon: "waveform")
            Spacer()
            if !embedded { ThemeSwitch() }
            Button { player.choose() } label: { Label("打开音频", systemImage: "folder") }
                .keyboardShortcut("o")
            Divider().frame(height: 15)
            HStack(spacing: 14) {
                Button { player.choose(lyricsOnly: true) } label: { Label("加载歌词", systemImage: "text.badge.plus") }
                generateMenu
                MusicButton(title: "编辑歌词与时间", icon: "pencil.line", size: 14) { editing = true }
                    .disabled(player.generation != nil)
                Menu {
                    Button("保存 LRC 歌词…") { player.save(.lrc) }
                    Button("保存 SRT 字幕…") { player.save(.srt) }
                } label: {
                    Label(player.dirty ? "保存 •" : "保存", systemImage: "square.and.arrow.down")
                }
                .disabled(player.lyrics.lines.isEmpty)
            }.disabled(player.current == nil)
            Divider().frame(height: 15)
            Button { if embedded { windows.showFloating() } else { windows.toggleFloating(minimize: true) } } label: { Label("悬浮窗", systemImage: "pip.enter") }
                .help("切换到悬浮窗")
        }
        .buttonStyle(.plain).menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 13, weight: .medium))
    }

    private var generateMenu: some View {
        Menu {
            Text("在本机转写，首次使用可能需下载语言模型")
            Button("普通话") { player.generate("zh-CN") }
            Button("英语") { player.generate("en-US") }
            Button("日语") { player.generate("ja-JP") }
            Button("粤语") { player.generate("yue-HK") }
        } label: { Label("生成歌词", systemImage: "waveform.badge.plus") }
        .menuStyle(.borderlessButton).fixedSize().disabled(player.generation != nil)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Text("拖入音频，开始听歌").font(.system(size: 24, weight: .semibold))
            Text("支持多选，自动加载同名 LRC 或 SRT 歌词").foregroundStyle(Color.primary.opacity(0.72))
            Button { player.choose() } label: {
                Label("选择音频", systemImage: "plus").font(.headline).padding(.horizontal, 22).padding(.vertical, 11)
                    .foregroundStyle(Color.onLauncherAccent).background(Color.launcherAccent, in: Capsule())
            }.buttonStyle(.plain).padding(.top, 6)
        }
    }

    private var noLyrics: some View {
        VStack(spacing: 16) {
            Image(systemName: "quote.bubble").font(.system(size: 32)).foregroundStyle(Color.launcherAccent)
            Text("还没有歌词").font(.title2.bold())
            HStack(spacing: 18) {
                Button("加载歌词…") { player.choose(lyricsOnly: true) }
                generateMenu
                Button("手动打轴") { editing = true }.disabled(player.generation != nil)
            }.buttonStyle(.plain)
            Text("可直接拖入 LRC 或 SRT 文件").foregroundStyle(Color.primary.opacity(0.72))
        }
    }

    private var footer: some View {
        @Bindable var audio = player.audio
        return VStack(spacing: 10) {
            HStack(spacing: 14) {
                Text(musicTime(audio.position))
                MusicProgress(player: player)
                Text(musicTime(audio.duration))
            }.font(.system(size: 12).monospacedDigit()).foregroundStyle(Color.primary.opacity(0.72))
            ZStack {
                MusicTransport(player: player)
                HStack(spacing: 8) {
                    MusicButton(title: "静音 / 恢复音量", icon: audio.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 14) {
                        if audio.volume > 0 { previousVolume = audio.volume; audio.volume = 0 }
                        else { audio.volume = previousVolume }
                    }
                    Slider(value: $audio.volume, in: 0...1).frame(width: 100).controlSize(.small)
                    Spacer()
                    Menu {
                        ForEach(MusicPlayer.Mode.allCases, id: \.self) { mode in
                            Button { player.mode = mode } label: { Label(mode.rawValue, systemImage: mode.icon) }
                        }
                    } label: { Label(player.mode.rawValue, systemImage: player.mode.icon) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    MusicButton(title: "播放列表", icon: "list.bullet", size: 16) { queueVisible.toggle() }
                        .popover(isPresented: $queueVisible) { playlist }
                }
            }.frame(height: 52)
        }
    }

    private var playlist: some View {
        VStack(spacing: 12) {
            HStack {
                Text("播放列表 · \(player.queue.count)").font(.headline)
                Spacer()
                Button("添加音频…") { queueVisible = false; player.choose(append: true) }
            }
            ScrollView {
                LazyVStack {
                    ForEach(player.queue, id: \.self) { url in
                        HStack {
                            Button {
                                player.select(url)
                                queueVisible = false
                            } label: {
                                Text(url.deletingPathExtension().lastPathComponent)
                                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(url.path)
                            if player.current == url { Image(systemName: "waveform") }
                            else { MusicButton(title: "移出列表", icon: "minus.circle", size: 12) { player.remove(url) } }
                        }.foregroundStyle(player.current == url ? Color.launcherAccent : .primary).frame(height: 30)
                    }
                }
            }
        }.padding().frame(width: 320, height: 310).launcherPresentation()
    }
}

private struct MusicScrollingLyrics: View {
    let player: MusicPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let active = player.line
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(player.lyrics.lines.indices, id: \.self) { i in
                            let line = player.lyrics.lines[i]
                            if !line.text.isEmpty {
                                Button { player.seek(line.start) } label: {
                                    Text(line.text).font(.system(size: 22, weight: .semibold))
                                        .multilineTextAlignment(.leading).lineSpacing(5)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .foregroundStyle(i == active ? Color.launcherAccent : Color.primary.opacity(0.64))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(i).help("跳转到 " + musicTime(line.start))
                            }
                        }
                    }.padding(.vertical, geo.size.height * 0.45)
                }
                .scrollIndicators(.hidden)
                .mask(LinearGradient(colors: [.clear, .white, .white, .white, .clear], startPoint: .top, endPoint: .bottom))
                .onChange(of: active, initial: true) { _, index in
                    if let index {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) { proxy.scrollTo(index, anchor: .center) }
                    } else if player.audio.position < (player.lyrics.lines.first?.start ?? 0) {
                        proxy.scrollTo(0, anchor: .center)
                    }
                }
            }
        }
    }
}
