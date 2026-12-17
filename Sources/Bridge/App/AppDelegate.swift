import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var mainWindows: [MainWindowController] = []
    private(set) var hotkeyWindow: HotkeyWindowController?
    let voice = VoiceController()
    private var globalHotkey: GlobalHotkey?
    private var localMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        Keybindings.shared.loadOrCreate()
        applyTheme()
        MenuBuilder.install(target: self)

        let s = SettingsStore.shared.settings
        openMainWindow(restore: s.general.restoreSessionsOnLaunch)

        hotkeyWindow = HotkeyWindowController()
        registerGlobalHotkey()
        installLocalMonitor()
        voice.activate()
        LaunchAtLogin.sync(enabled: s.general.launchAtLogin)
        ConfigWatcher.shared.start()
        ShellIntegration.install()

        observers.append(NotificationCenter.default.addObserver(forName: .bridgeSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .bridgeKeybindingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                MenuBuilder.install(target: self)
                self.registerGlobalHotkey()
            }
        })
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindows.isEmpty { openMainWindow(restore: true) } else { mainWindows.first?.showWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        SettingsStore.shared.settings.general.quitWhenAllWindowsClosed
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let programs = (mainWindows + [hotkeyWindow].compactMap { $0 })
            .flatMap { $0.workspace.allSessions }.compactMap { $0.surface.foregroundProgram }
        if SettingsStore.shared.settings.general.confirmBeforeQuit, !programs.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Quit Bridge?"
            let list = Array(Set(programs)).sorted().joined(separator: ", ")
            alert.informativeText = "\(list) \(programs.count == 1 ? "is" : "are") still running. Quitting will end \(programs.count == 1 ? "it" : "them")."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        mainWindows.forEach { $0.persist() }
        hotkeyWindow?.persist()
        return .terminateNow
    }

    // MARK: - Windows

    @discardableResult
    func openMainWindow(restore: Bool) -> MainWindowController {
        let wc = MainWindowController(workspaceFile: mainWindows.isEmpty ? BridgePaths.workspaceFile : nil, restore: restore && mainWindows.isEmpty)
        mainWindows.append(wc)
        wc.onClose = { [weak self, weak wc] in
            guard let self, let wc else { return }
            self.mainWindows.removeAll { $0 === wc }
        }
        wc.showWindow(nil)
        return wc
    }

    /// Opens a new window containing a tab torn out of another window, placed under the cursor.
    func openWindow(adopting tab: Tab, at p: NSPoint) {
        let wc = MainWindowController(workspaceFile: nil, restore: false, createInitialTab: false)
        mainWindows.append(wc)
        wc.onClose = { [weak self, weak wc] in
            guard let self, let wc else { return }
            self.mainWindows.removeAll { $0 === wc }
        }
        wc.adopt(tab)
        if let window = wc.window {
            let size = window.frame.size
            var origin = NSPoint(x: p.x - 120, y: p.y + 20 - size.height)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? NSScreen.main {
                let v = screen.visibleFrame
                origin.x = max(v.minX, min(origin.x, v.maxX - size.width))
                origin.y = max(v.minY, min(origin.y, v.maxY - size.height))
            }
            window.setFrameOrigin(origin)
        }
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// Topmost visible Bridge window under screen point `p`. A higher window level (the always-on-top
    /// hotkey window, a pinned window) wins over front-to-back order.
    func windowController(at p: NSPoint) -> MainWindowController? {
        var best: (wc: MainWindowController, level: Int)?
        for window in NSApp.orderedWindows where window.isVisible && window.frame.contains(p) {
            guard let wc = window.windowController as? MainWindowController else { continue }
            if best == nil || window.level.rawValue > best!.level { best = (wc, window.level.rawValue) }
        }
        return best?.wc
    }

    var activeWindowController: MainWindowController? {
        if let wc = NSApp.keyWindow?.windowController as? MainWindowController { return wc }
        if let wc = NSApp.mainWindow?.windowController as? MainWindowController { return wc }
        return mainWindows.first
    }

    // MARK: - Actions

    @objc func performMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = BridgeAction(rawValue: raw) else { return }
        perform(action)
    }

    func perform(_ action: BridgeAction) {
        switch action {
        case .toggleHotkeyWindow: hotkeyWindow?.toggle()
        case .openSettings: SettingsWindowController.shared.show(tab: nil)
        case .showKeybindings: SettingsWindowController.shared.show(tab: .keyboard)
        case .newWindow: openMainWindow(restore: false)
        case .toggleTabLayout:
            let cur = SettingsStore.shared.settings.appearance.tabLayout
            SettingsStore.shared.settings.appearance.tabLayout = (cur == .top) ? .left : .top
        default:
            // A non-terminal window (Settings, dialogs) is in front: ⌘W closes it, other tab actions are ignored.
            if let key = NSApp.keyWindow, !(key.windowController is MainWindowController) {
                if action == .closeTab { key.performClose(nil) }
                else if action == .newTab || action == .newClaudeTab { activeWindowController?.perform(action) }
                return
            }
            if let wc = activeWindowController { wc.perform(action) }
            else if action == .newTab || action == .newClaudeTab { openMainWindow(restore: false).perform(action) }
        }
    }

    @objc func openWebsite(_ sender: Any?) { NSWorkspace.shared.open(BridgeBrand.website) }
    @objc func showRemote(_ sender: Any?) { RemoteWindow.show() }
    @objc func openSettingsFolder(_ sender: Any?) { NSWorkspace.shared.open(BridgePaths.appSupport) }

    // MARK: - Global hotkey + local keys

    private func registerGlobalHotkey() {
        globalHotkey = nil
        guard SettingsStore.shared.settings.hotkeyWindow.enabled,
              let combo = Keybindings.shared.combo(for: .toggleHotkeyWindow) else { return }
        globalHotkey = GlobalHotkey(combo: combo) { [weak self] in
            NSLog("hotkey callback -> toggle")
            Task { @MainActor in self?.hotkeyWindow?.toggle() }
        }
    }

    private var flagsMonitor: Any?

    private func installLocalMonitor() {
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            MainActor.assumeIsolated { KeyState.shared.commandHeld = event.modifierFlags.contains(.command) }
            return event
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Ctrl+Tab / Ctrl+Shift+Tab cycle tabs (not expressible as menu key equivalents).
            if event.keyCode == 48, event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control) {
                let back = event.modifierFlags.contains(.shift)
                self.activeWindowController?.perform(back ? .previousTab : .nextTab)
                return nil
            }
            return event
        }
    }

    private func settingsChanged() {
        applyTheme()
        registerGlobalHotkey()
        LaunchAtLogin.sync(enabled: SettingsStore.shared.settings.general.launchAtLogin)
        (mainWindows + [hotkeyWindow].compactMap { $0 }).forEach { $0.applySettings() }
        voice.settingsChanged()
    }

    private func applyTheme() {
        switch SettingsStore.shared.settings.appearance.theme {
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system: NSApp.appearance = nil
        }
    }
}

enum LaunchAtLogin {
    static func sync(enabled: Bool) {
        let svc = SMAppService.mainApp
        do {
            if enabled, svc.status != .enabled { try svc.register() }
            if !enabled, svc.status == .enabled { try svc.unregister() }
        } catch {
            // Fails when running from a build folder; harmless.
        }
    }
}
