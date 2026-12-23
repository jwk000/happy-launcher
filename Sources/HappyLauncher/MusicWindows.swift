import AppKit
import SwiftUI

@MainActor @Observable
final class MusicWindows {
    private unowned let desktop: FloatingWindows
    init(desktop: FloatingWindows) { self.desktop = desktop }
    let player = MusicPlayer()
    private var main: NSWindow?
    private var panel: FloatingPanel? { desktop.panels[.music] }
    private let defaults = VaultPreferences.current
    private(set) var floating = false
    private(set) var locked = false
    private(set) var compact = VaultPreferences.current.bool(forKey: "music.compact")
    private(set) var pinned = !VaultPreferences.current.bool(forKey: "music.unpinned")
    var menuChanged: (() -> Void)?

    func show() {
        if main == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 620),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "HappyLauncher · 音乐播放器"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MusicPlayerView(windows: self, player: player).launcherTheme())
            window.contentMinSize = NSSize(width: 800, height: 530)
            window.center()
            window.setFrameAutosaveName("HappyMusicWindow")
            main = window
        }
        NSApp.activate(ignoringOtherApps: true)
        main?.deminiaturize(nil)
        main?.makeKeyAndOrderFront(nil)
    }

    func toggleFloating(minimize: Bool = false) {
        if floating && locked { lock(false); return }
        if floating && !minimize {
            desktop.close(.music)
            floating = false
            menuChanged?()
        } else {
            showFloating()
            if minimize { main?.orderOut(nil) }
        }
    }

    func showFloating() {
        let window = desktop.panel(.music) { FloatingMusicView(windows: self, player: player) }
        lock(false)
        resize()
        window.level = pinned ? .floating : .normal
        floating = true
        desktop.present(window)
        menuChanged?()
    }

    func restore() {
        if floating { toggleFloating() }
        show()
    }

    func lock(_ value: Bool) {
        locked = value
        panel?.ignoresMouseEvents = value
        menuChanged?()
    }

    func togglePinned() {
        pinned.toggle()
        defaults.set(!pinned, forKey: "music.unpinned")
        panel?.level = pinned ? .floating : .normal
    }

    func toggleSize() {
        compact.toggle()
        defaults.set(compact, forKey: "music.compact")
        resize()
    }

    private func resize() {
        guard let panel else { return }
        desktop.place(panel, size: compact ? NSSize(width: 368, height: 76) : NSSize(width: 456, height: 148))
    }
}

struct MusicDragArea: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ nsView: Handle, context: Context) {}
}
