import Carbon.HIToolbox
import Foundation
import os

private let log = Logger(subsystem: "ca.ugomedia.bridge", category: "hotkey")

/// System-wide hotkey via Carbon. Works without Accessibility permission.
final class GlobalHotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let callback: () -> Void
    nonisolated(unsafe) private static var nextID: UInt32 = 1

    init?(combo: KeyCombo, callback: @escaping () -> Void) {
        guard let code = combo.carbonKeyCode else { return nil }
        self.callback = callback

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(noErr) }
            log.info("global hotkey pressed")
            Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue().callback()
            return OSStatus(noErr)
        }, 1, &spec, selfPtr, &handlerRef)
        guard installStatus == noErr else { return nil }

        let id = EventHotKeyID(signature: OSType(0x48454C4D), id: Self.nextID) // "HELM"
        Self.nextID += 1
        let status = RegisterEventHotKey(code, combo.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        log.info("RegisterEventHotKey \(combo.display, privacy: .public) code=\(code) mods=\(combo.carbonModifiers) status=\(status)")
        if status != noErr {
            if let h = handlerRef { RemoveEventHandler(h) }
            return nil
        }
    }

    deinit {
        if let h = hotKeyRef { UnregisterEventHotKey(h) }
        if let e = handlerRef { RemoveEventHandler(e) }
    }
}
