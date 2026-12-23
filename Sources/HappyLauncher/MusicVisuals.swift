import SwiftUI

struct MusicCover: View {
    let player: MusicPlayer
    var body: some View {
        ZStack {
            if let image = player.artwork {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [.launcherAccent, Color(red: 0.20, green: 0.52, blue: 0.63), .launcherLilac],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note").resizable().scaledToFit().scaleEffect(0.48)
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.3), radius: 4)
            }
        }.aspectRatio(1, contentMode: .fit).clipped()
    }
}

struct MusicDisc: View {
    let player: MusicPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let levels = player.audio.levels
            ZStack {
                Circle().fill(AngularGradient(colors: [.launcherAccent, .launcherLilac, .launcherAccent], center: .center))
                    .blur(radius: size * 0.09).opacity(0.26).padding(size * 0.13)
                Canvas { ctx, bounds in
                    let center = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
                    let radius = size * 0.35
                    let n = levels.count * 3
                    for i in 0..<n {
                        let a = Double(i) * 2 * .pi / Double(n)
                        let strength = reduceMotion ? 0 : Double(levels[i % levels.count])
                        let from = radius + size * 0.032
                        let to = from + size * (0.009 + 0.093 * strength)
                        var path = Path()
                        path.move(to: CGPoint(x: center.x + cos(a) * from, y: center.y + sin(a) * from))
                        path.addLine(to: CGPoint(x: center.x + cos(a) * to, y: center.y + sin(a) * to))
                        ctx.stroke(path, with: .linearGradient(Gradient(colors: [.launcherAccent, .launcherLilac]),
                                   startPoint: .zero, endPoint: CGPoint(x: size, y: size)),
                                   style: StrokeStyle(lineWidth: size * 0.006, lineCap: .round))
                    }
                }
                let black = Color(red: 0.03, green: 0.045, blue: 0.065)
                let light = Color(red: 0.17, green: 0.22, blue: 0.26)
                Circle().fill(AngularGradient(colors: [black, light, black, black, light, black, black],
                                              center: .center, angle: .degrees(-80)))
                    .overlay {
                        ForEach(0..<24, id: \.self) { i in
                            Circle().stroke(.white.opacity(i % 4 == 0 ? 0.10 : 0.05), lineWidth: 0.7)
                                .padding(CGFloat(i) * size * 0.006)
                        }
                    }
                    .frame(width: size * 0.70)
                MusicCover(player: player)
                    .frame(width: size * (player.artwork == nil ? 0.30 : 0.52), height: size * (player.artwork == nil ? 0.30 : 0.52))
                    .clipShape(Circle()).overlay(Circle().strokeBorder(.white.opacity(0.3)))
                    .rotationEffect(.degrees(reduceMotion || player.artwork == nil ? 0 : player.audio.position * 10))
            }.frame(width: size, height: size).position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
    }
}

struct MusicButton: View {
    let title: String
    let icon: String
    var size: CGFloat = 15
    var filled = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .semibold))
                .foregroundStyle(filled ? Color.onLauncherAccent : .primary)
                .frame(width: size * 2, height: size * 2)
                .background(filled ? Color.launcherAccent : Color.primary.opacity(hover ? 0.14 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
        .onHover { hover = $0 }
    }
}

struct MusicProgress: View {
    let player: MusicPlayer
    var slim = false
    @State private var preview: Double?
    @State private var hover = false
    var body: some View {
        let total = max(0.001, player.audio.duration)
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let x = min(width, width * (preview ?? player.audio.position) / total)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.16))
                Capsule().fill(LinearGradient(colors: [.launcherAccent, .launcherLilac], startPoint: .leading, endPoint: .trailing))
                    .frame(width: x)
                if hover || preview != nil {
                    Circle().fill(Color.primary).frame(width: 10, height: 10).offset(x: x - 5)
                }
            }
            .frame(height: slim ? 3 : 5)
            .frame(height: geo.size.height).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged {
                preview = total * max(0, min(1, $0.location.x / width))
            }.onEnded { _ in
                if let preview { player.seek(preview) }
                preview = nil
            })
            .onHover { hover = $0 }
        }.frame(height: slim ? 10 : 18).accessibilityLabel("播放进度")
    }
}

func musicTime(_ time: Double) -> String {
    String(format: "%02d:%02d", Int(time) / 60, Int(time) % 60)
}

struct MusicTransport: View {
    let player: MusicPlayer
    var small = false
    var body: some View {
        HStack(spacing: small ? 5 : 16) {
            MusicButton(title: "上一首", icon: "backward.fill", size: small ? 13 : 18) { player.step(-1) }
            MusicButton(title: player.audio.playing ? "暂停" : "播放",
                        icon: player.audio.playing ? "pause.fill" : "play.fill",
                        size: small ? 18 : 25, filled: true) { player.toggle() }
            MusicButton(title: "下一首", icon: "forward.fill", size: small ? 13 : 18) { player.step(1) }
        }
    }
}
