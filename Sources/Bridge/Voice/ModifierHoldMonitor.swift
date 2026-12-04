import AppKit

/// Reports press/release of a single modifier key (Fn by default) while Bridge is frontmost.
@MainActor
final class ModifierHoldMonitor {
    var key: VoiceKey = .fn
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    private var monitor: Any?
    private var isDown = false

    func start() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        isDown = false
    }

    private func handle(_ event: NSEvent) {
        let (code, flag) = Self.keyInfo(key)
        guard event.keyCode == code else { return }
        let down = event.modifierFlags.contains(flag)
        if down, !isDown { isDown = true; onDown?() }
        else if !down, isDown { isDown = false; onUp?() }
    }

    static func keyInfo(_ k: VoiceKey) -> (UInt16, NSEvent.ModifierFlags) {
        switch k {
        case .fn: return (63, .function)
        case .leftOption: return (58, .option)
        case .rightOption: return (61, .option)
        case .rightCommand: return (54, .command)
        case .rightControl: return (62, .control)
        case .leftControl: return (59, .control)
        }
    }

    static func displayName(_ k: VoiceKey) -> String {
        switch k {
        case .fn: return "Fn / 🌐"
        case .leftOption: return "Left ⌥"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .rightControl: return "Right ⌃"
        case .leftControl: return "Left ⌃"
        }
    }
}
