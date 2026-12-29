import AppKit
import Carbon.HIToolbox
import Observation

enum BridgeAction: String, Codable, CaseIterable {
    case newTab, newClaudeTab, closeTab, nextTab, previousTab
    case selectTab1, selectTab2, selectTab3, selectTab4, selectTab5, selectTab6, selectTab7, selectTab8, selectTab9
    case newWindow
    case splitRight, splitDown, nextPane, previousPane, togglePaneZoom
    case renameTab, clearTerminal
    case zoomIn, zoomOut, zoomReset
    case openSettings, showKeybindings
    case toggleHotkeyWindow, togglePinOnTop, toggleTabLayout, toggleRichInput, toggleActivity, toggleToolCalls

    var title: String {
        switch self {
        case .newTab: return "New Tab"
        case .newClaudeTab: return "New Claude Session"
        case .closeTab: return "Close Pane or Tab"
        case .nextTab: return "Activate Next Tab"
        case .previousTab: return "Activate Previous Tab"
        case .selectTab1: return "Switch to Tab 1"
        case .selectTab2: return "Switch to Tab 2"
        case .selectTab3: return "Switch to Tab 3"
        case .selectTab4: return "Switch to Tab 4"
        case .selectTab5: return "Switch to Tab 5"
        case .selectTab6: return "Switch to Tab 6"
        case .selectTab7: return "Switch to Tab 7"
        case .selectTab8: return "Switch to Tab 8"
        case .selectTab9: return "Switch to Tab 9"
        case .newWindow: return "New Window"
        case .splitRight: return "Split Pane Right"
        case .splitDown: return "Split Pane Down"
        case .nextPane: return "Activate Next Pane"
        case .previousPane: return "Activate Previous Pane"
        case .togglePaneZoom: return "Toggle Maximize Active Pane"
        case .renameTab: return "Rename Tab"
        case .clearTerminal: return "Clear Terminal"
        case .zoomIn: return "Increase Font Size"
        case .zoomOut: return "Decrease Font Size"
        case .zoomReset: return "Reset Font Size"
        case .openSettings: return "Settings…"
        case .showKeybindings: return "Keyboard Shortcuts"
        case .toggleHotkeyWindow: return "Toggle Hotkey Window"
        case .togglePinOnTop: return "Toggle Pin Window on Top"
        case .toggleTabLayout: return "Toggle Tabs Top / Left"
        case .toggleRichInput: return "Toggle Rich Input"
        case .toggleActivity: return "Toggle Activity Panel"
        case .toggleToolCalls: return "Toggle Simple / Detailed Tool Calls"
        }
    }

    /// Global actions are registered system-wide (work when Bridge is not frontmost).
    var isGlobal: Bool { self == .toggleHotkeyWindow }

    var tabIndex: Int? {
        switch self {
        case .selectTab1: return 0; case .selectTab2: return 1; case .selectTab3: return 2
        case .selectTab4: return 3; case .selectTab5: return 4; case .selectTab6: return 5
        case .selectTab7: return 6; case .selectTab8: return 7; case .selectTab9: return 8
        default: return nil
        }
    }
}

struct Keybinding: Codable, Equatable, Identifiable {
    var action: BridgeAction
    var keys: String          // e.g. "shift+cmd+t", "cmd+]", "ctrl+g". Empty = unbound.
    var id: String { action.rawValue }
}

/// A parsed key combination usable for NSMenuItem key equivalents and Carbon hotkeys.
struct KeyCombo: Equatable {
    var key: String                    // single lowercase character or named key
    var modifiers: NSEvent.ModifierFlags

    static func parse(_ s: String) -> KeyCombo? {
        let parts = s.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last, !last.isEmpty else { return nil }
        var mods: NSEvent.ModifierFlags = []
        for p in parts.dropLast() {
            switch p {
            case "cmd", "command", "⌘": mods.insert(.command)
            case "shift", "⇧": mods.insert(.shift)
            case "opt", "option", "alt", "⌥": mods.insert(.option)
            case "ctrl", "control", "⌃": mods.insert(.control)
            default: return nil
            }
        }
        return KeyCombo(key: last, modifiers: mods)
    }

    /// Key equivalent string for NSMenuItem.
    var keyEquivalent: String {
        switch key {
        case "enter", "return": return "\r"
        case "tab": return "\t"
        case "space": return " "
        case "esc", "escape": return "\u{1b}"
        case "delete", "backspace": return "\u{8}"
        case "up": return String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "down": return String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "left": return String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "right": return String(UnicodeScalar(NSRightArrowFunctionKey)!)
        default:
            if key.hasPrefix("f"), let n = Int(key.dropFirst()), (1...12).contains(n) {
                return String(UnicodeScalar(NSF1FunctionKey + n - 1)!)
            }
            return key
        }
    }

    var display: String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        let k: String
        switch key {
        case "enter", "return": k = "↩"
        case "tab": k = "⇥"
        case "space": k = "Space"
        case "esc", "escape": k = "⎋"
        case "up": k = "↑"; case "down": k = "↓"; case "left": k = "←"; case "right": k = "→"
        default: k = key.uppercased()
        }
        return out + k
    }

    /// Carbon virtual key code (US layout) for global hotkeys.
    var carbonKeyCode: UInt32? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "`": kVK_ANSI_Grave, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
            "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            "space": kVK_Space, "enter": kVK_Return, "return": kVK_Return, "tab": kVK_Tab, "esc": kVK_Escape,
            "escape": kVK_Escape, "delete": kVK_Delete, "backspace": kVK_Delete,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        ]
        return map[key].map { UInt32($0) }
    }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if modifiers.contains(.command) { m |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { m |= UInt32(shiftKey) }
        if modifiers.contains(.option) { m |= UInt32(optionKey) }
        if modifiers.contains(.control) { m |= UInt32(controlKey) }
        return m
    }
}

@MainActor
@Observable
final class Keybindings {
    static let shared = Keybindings()

    static let defaults: [Keybinding] = [
        .init(action: .newTab, keys: "cmd+t"),
        .init(action: .newClaudeTab, keys: "shift+cmd+a"),
        .init(action: .closeTab, keys: "cmd+w"),
        .init(action: .nextTab, keys: "shift+cmd+]"),
        .init(action: .previousTab, keys: "shift+cmd+["),
        .init(action: .selectTab1, keys: "cmd+1"), .init(action: .selectTab2, keys: "cmd+2"),
        .init(action: .selectTab3, keys: "cmd+3"), .init(action: .selectTab4, keys: "cmd+4"),
        .init(action: .selectTab5, keys: "cmd+5"), .init(action: .selectTab6, keys: "cmd+6"),
        .init(action: .selectTab7, keys: "cmd+7"), .init(action: .selectTab8, keys: "cmd+8"),
        .init(action: .selectTab9, keys: "cmd+9"),
        .init(action: .newWindow, keys: "cmd+n"),
        .init(action: .splitRight, keys: "cmd+d"),
        .init(action: .splitDown, keys: "shift+cmd+d"),
        .init(action: .nextPane, keys: "cmd+]"),
        .init(action: .previousPane, keys: "cmd+["),
        .init(action: .togglePaneZoom, keys: "shift+cmd+enter"),
        .init(action: .renameTab, keys: "shift+cmd+r"),
        .init(action: .clearTerminal, keys: "cmd+k"),
        .init(action: .zoomIn, keys: "cmd+="),
        .init(action: .zoomOut, keys: "cmd+-"),
        .init(action: .zoomReset, keys: "cmd+0"),
        .init(action: .openSettings, keys: "cmd+,"),
        .init(action: .showKeybindings, keys: "cmd+/"),
        .init(action: .toggleHotkeyWindow, keys: "shift+cmd+t"),
        .init(action: .togglePinOnTop, keys: "shift+cmd+p"),
        .init(action: .toggleTabLayout, keys: "shift+cmd+b"),
        .init(action: .toggleRichInput, keys: "ctrl+g"),
        .init(action: .toggleActivity, keys: "shift+cmd+i"),
        .init(action: .toggleToolCalls, keys: "shift+cmd+o"),
    ]

    private(set) var bindings: [Keybinding] = Keybindings.defaults

    func loadOrCreate() {
        let url = BridgePaths.keybindingsFile
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Keybinding].self, from: data) {
            // Merge: keep saved keys, add any new actions with their defaults.
            var merged: [Keybinding] = []
            for d in Self.defaults {
                merged.append(saved.first { $0.action == d.action } ?? d)
            }
            bindings = merged
        } else {
            bindings = Self.defaults
            save()
        }
    }

    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(bindings) { try? data.write(to: BridgePaths.keybindingsFile, options: .atomic) }
    }

    func reload() {
        loadOrCreate()
        NotificationCenter.default.post(name: .bridgeKeybindingsChanged, object: nil)
    }

    func resetToDefaults() {
        bindings = Self.defaults
        save()
        NotificationCenter.default.post(name: .bridgeKeybindingsChanged, object: nil)
    }

    func combo(for action: BridgeAction) -> KeyCombo? {
        guard let b = bindings.first(where: { $0.action == action }), !b.keys.isEmpty else { return nil }
        return KeyCombo.parse(b.keys)
    }
}

extension Keybindings {
    func set(_ keys: String, for action: BridgeAction) {
        if let i = bindings.firstIndex(where: { $0.action == action }) { bindings[i].keys = keys }
        else { bindings.append(Keybinding(action: action, keys: keys)) }
        save()
        NotificationCenter.default.post(name: .bridgeKeybindingsChanged, object: nil)
    }
}
