import AppKit

/// Push-to-talk: hold the voice key, speak, release. Finalized phrases stream into the terminal live;
/// the HUD shows what's still being recognised.
@MainActor
final class VoiceController {
    private let monitor = ModifierHoldMonitor()
    private let engine = DictationEngine()
    private let hud = VoiceHUDController()

    private var target: TerminalSurface?
    private var pressedAt: Date?
    private var streamedCount = 0
    private var keyDownMonitor: Any?
    private var holding = false
    private var cancelled = false
    private var pendingStop = false

    private var settings: BridgeSettings.Voice { SettingsStore.shared.settings.voice }

    func activate() {
        monitor.onDown = { [weak self] in self?.keyDown() }
        monitor.onUp = { [weak self] in self?.keyUp() }
        settingsChanged()
    }

    func settingsChanged() {
        monitor.key = settings.key
        if settings.enabled { monitor.start() } else { monitor.stop() }
        hud.model.keyName = ModifierHoldMonitor.displayName(settings.key)
    }

    private func keyDown() {
        guard !holding, settings.enabled, NSApp.isActive else { return }
        guard let wc = (NSApp.delegate as? AppDelegate)?.activeWindowController,
              let session = wc.activeSession, let window = wc.window, window.isKeyWindow else { return }
        target = session.surface
        pressedAt = Date()
        holding = true
        cancelled = false
        pendingStop = false
        streamedCount = 0
        hud.show(over: window)
        hud.model.state = .starting
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.cancelForKeystroke() }
            return event
        }
        Task { await beginCapture() }
    }

    private func beginCapture() async {
        guard await DictationEngine.requestMicrophoneAccess() else {
            hud.model.state = .error("Microphone access denied. Enable it in System Settings › Privacy & Security › Microphone.")
            finish(after: 3)
            return
        }
        guard holding, !cancelled else { finish(after: 0); return }
        engine.onUpdate = { [weak self] u in self?.handle(u) }
        do {
            try await engine.start(locale: Locale(identifier: settings.localeIdentifier))
            hud.model.state = .listening
            if pendingStop { await finishCapture() }
        } catch {
            hud.model.state = .error(error.localizedDescription)
            finish(after: 3)
        }
    }

    private func handle(_ u: DictationEngine.Update) {
        hud.model.finalText = u.finalText
        hud.model.volatileText = u.volatileText
        guard settings.streamFinalsLive, let target else { return }
        let f = u.finalText
        if f.count > streamedCount {
            let delta = String(f.dropFirst(streamedCount))
            target.insertText(delta)
            streamedCount = f.count
        }
    }

    private func keyUp() {
        guard holding else { return }
        holding = false
        if engine.isRunning {
            Task { await finishCapture() }
        } else {
            pendingStop = true   // engine still starting; beginCapture will finish for us
            let held = Date().timeIntervalSince(pressedAt ?? Date())
            if held * 1000 < Double(settings.minimumHoldMilliseconds) { cancelled = true }
        }
    }

    private func finishCapture() async {
        let held = Date().timeIntervalSince(pressedAt ?? Date())
        let tooShort = held * 1000 < Double(settings.minimumHoldMilliseconds)
        if tooShort || cancelled {
            await engine.cancel()
            finish(after: 0)
            return
        }
        hud.model.state = .finishing
        let text = await engine.stop()
        if let target {
            let remaining = String(text.dropFirst(min(streamedCount, text.count)))
            if !remaining.isEmpty { target.insertText(remaining) }
            if settings.submitOnRelease, !text.isEmpty { target.submit() }
        }
        hud.model.finalText = text
        hud.model.volatileText = ""
        finish(after: text.isEmpty ? 0.6 : 0.35)
    }

    private func cancelForKeystroke() {
        guard holding else { return }
        cancelled = true
        holding = false
        Task { await engine.cancel(); finish(after: 0) }
    }

    private func finish(after delay: TimeInterval) {
        if let m = keyDownMonitor { NSEvent.removeMonitor(m) }
        keyDownMonitor = nil
        target = nil
        pendingStop = false
        hud.hide(after: delay)
    }
}
