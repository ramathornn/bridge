import AppKit
import os

private let log = Logger(subsystem: "ca.ugomedia.bridge", category: "hotkey")

/// The dedicated hotkey window: toggled system-wide, pinned to a screen edge, floats above everything.
@MainActor
final class HotkeyWindowController: MainWindowController {
    override var isHotkeyWindow: Bool { true }

    /// Hotkey settings as last applied; the window only snaps back to its configured edge when these change.
    private var appliedSettings = SettingsStore.shared.settings.hotkeyWindow
    private static let frameKey = "HotkeyWindowRelativeFrame"

    init() {
        super.init(workspaceFile: BridgePaths.hotkeyWorkspaceFile, restore: true)
        chrome.pinned = SettingsStore.shared.settings.hotkeyWindow.alwaysOnTop
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func configureWindow(_ window: NSWindow) {
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.animationBehavior = .none   // show/hide instantly, no fade
    }

    func toggle() {
        guard let window else { log.error("toggle: no window"); return }
        log.info("toggle: visible=\(window.isVisible) key=\(window.isKeyWindow)")
        // Visible on screen → hide, even when another app (e.g. Chrome) has focus. The window is
        // pinned/always-on-top, so "visible" means the user can see it, regardless of who is active.
        if window.isVisible, !window.isMiniaturized {
            hide()
            return
        }
        show()
    }

    func show() {
        guard let window else { return }
        // Come back exactly as last seen (e.g. after a Magnet "maximize"); only the first show,
        // or a change to the hotkey settings, uses the configured edge and size.
        if let rel = savedFrame { apply(relative: rel) } else { position() }
        applyLevel()
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == .current ? nil : front
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusActive()
    }

    /// The app that was in front when the window was summoned; it gets the focus back on hide.
    private var previousApp: NSRunningApplication?

    /// `returnFocus` is false when the window hides because it already lost focus to something else.
    private func hide(returnFocus: Bool = true) {
        rememberFrame()
        window?.orderOut(nil)
        let previous = previousApp
        previousApp = nil
        guard returnFocus, NSApp.isActive else { return }
        // Otherwise Bridge stays the active app with nothing on screen, and the next ⌘T lands here.
        if let previous, !previous.isTerminated {
            if #available(macOS 14.0, *) { NSApp.yieldActivation(to: previous) }
            previous.activate(options: [])
        } else if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
            NSApp.hide(nil)
        }
    }

    override func applySettings() {
        super.applySettings()
        applyLevel()
        let s = SettingsStore.shared.settings.hotkeyWindow
        guard s != appliedSettings else { return }
        appliedSettings = s
        savedFrame = nil
        if window?.isVisible == true { position() }
    }

    private func applyLevel() {
        let s = SettingsStore.shared.settings.hotkeyWindow
        chrome.pinned = s.alwaysOnTop
        window?.level = s.alwaysOnTop ? .floating : .normal
    }

    /// The screen the window should appear on: the one under the mouse when configured, else the main one.
    private func targetScreen() -> NSScreen {
        let s = SettingsStore.shared.settings.hotkeyWindow
        let mouse = NSEvent.mouseLocation
        return (s.showOnActiveScreen ? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } : nil)
            ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func position() {
        guard let window else { return }
        let s = SettingsStore.shared.settings.hotkeyWindow
        let f = targetScreen().visibleFrame
        let w = f.width * CGFloat(max(10, min(100, s.widthPercent))) / 100
        let h = f.height * CGFloat(max(10, min(100, s.heightPercent))) / 100
        var rect = NSRect(x: f.minX, y: f.maxY - h, width: w, height: h)
        switch s.pinPosition {
        case .right: rect.origin.x = f.maxX - w
        case .left: rect.origin.x = f.minX
        case .top: rect.origin.x = f.minX + (f.width - w) / 2; rect.origin.y = f.maxY - h
        case .bottom: rect.origin.x = f.minX + (f.width - w) / 2; rect.origin.y = f.minY
        }
        window.setFrame(rect, display: true)
    }

    // MARK: Frame memory

    /// Last visible frame as fractions of its screen's visible area, so the same size and place come back
    /// on whichever screen the window shows on next, and after a relaunch.
    private var savedFrame: NSRect? {
        get {
            guard let a = UserDefaults.standard.array(forKey: Self.frameKey) as? [Double], a.count == 4,
                  a[2] > 0, a[3] > 0 else { return nil }
            return NSRect(x: a[0], y: a[1], width: a[2], height: a[3])
        }
        set {
            if let r = newValue {
                UserDefaults.standard.set([r.minX, r.minY, r.width, r.height], forKey: Self.frameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.frameKey)
            }
        }
    }

    private func rememberFrame() {
        guard let window, window.isVisible, !window.isMiniaturized, let screen = window.screen else { return }
        let v = screen.visibleFrame
        guard v.width > 0, v.height > 0 else { return }
        let f = window.frame
        savedFrame = NSRect(x: (f.minX - v.minX) / v.width, y: (f.minY - v.minY) / v.height,
                            width: f.width / v.width, height: f.height / v.height)
    }

    private func apply(relative rel: NSRect) {
        guard let window else { return }
        let v = targetScreen().visibleFrame
        var r = NSRect(x: v.minX + rel.minX * v.width, y: v.minY + rel.minY * v.height,
                       width: rel.width * v.width, height: rel.height * v.height)
        r.size.width = max(window.minSize.width, min(r.width, v.width))
        r.size.height = max(window.minSize.height, min(r.height, v.height))
        r.origin.x = max(v.minX, min(r.minX, v.maxX - r.width))
        r.origin.y = max(v.minY, min(r.minY, v.maxY - r.height))
        window.setFrame(r.integral, display: true)
    }

    func windowDidMove(_ notification: Notification) { rememberFrame() }
    func windowDidResize(_ notification: Notification) { rememberFrame() }

    // Close button hides instead of closing; sessions keep running.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        if SettingsStore.shared.settings.hotkeyWindow.autohideOnBlur { hide(returnFocus: false) }
    }
}
