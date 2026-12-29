import Foundation
import Observation

enum ThemeMode: String, Codable, CaseIterable { case light, dark, system }
enum TabLayout: String, Codable, CaseIterable { case top, left }
enum CursorStyleSetting: String, Codable, CaseIterable { case bar, block, underline }
enum PinPosition: String, Codable, CaseIterable { case left, right, top, bottom }
enum WorkingDirectoryMode: String, Codable, CaseIterable { case previousSession, home, custom }
enum NewTabPlacement: String, Codable, CaseIterable { case afterCurrent, end }
enum VoiceKey: String, Codable, CaseIterable { case fn, rightOption, leftOption, rightCommand, rightControl, leftControl }
enum ClipboardAccess: String, Codable, CaseIterable { case deny, allow }
/// How a Claude Code session is shown: `simple` folds tool calls into rows, `detailed` is the raw terminal.
enum ToolCallView: String, Codable, CaseIterable { case simple, detailed }

extension KeyedDecodingContainer {
    func get<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback
    }
}

struct BridgeSettings: Codable, Equatable {
    struct General: Codable, Equatable {
        var restoreSessionsOnLaunch = true
        var launchAtLogin = false
        var confirmBeforeQuit = true
        var defaultShell = ""                  // empty = your login shell
        var workingDirectoryMode: WorkingDirectoryMode = .previousSession
        var customWorkingDirectory = ""
        var newTabPlacement: NewTabPlacement = .afterCurrent
        var scrollbackLines = 50_000
        var quitWhenAllWindowsClosed = false

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            restoreSessionsOnLaunch = c.get(.restoreSessionsOnLaunch, f.restoreSessionsOnLaunch)
            launchAtLogin = c.get(.launchAtLogin, f.launchAtLogin)
            confirmBeforeQuit = c.get(.confirmBeforeQuit, f.confirmBeforeQuit)
            defaultShell = c.get(.defaultShell, f.defaultShell)
            workingDirectoryMode = c.get(.workingDirectoryMode, f.workingDirectoryMode)
            customWorkingDirectory = c.get(.customWorkingDirectory, f.customWorkingDirectory)
            newTabPlacement = c.get(.newTabPlacement, f.newTabPlacement)
            scrollbackLines = c.get(.scrollbackLines, f.scrollbackLines)
            quitWhenAllWindowsClosed = c.get(.quitWhenAllWindowsClosed, f.quitWhenAllWindowsClosed)
        }
    }
    struct Appearance: Codable, Equatable {
        var theme: ThemeMode = .light
        var fontName = "Menlo"
        var fontSize: Double = 14
        var cursorStyle: CursorStyleSetting = .bar
        var cursorBlink = true
        var tabLayout: TabLayout = .top
        var sidebarWidth: Double = 230
        var windowOpacity: Double = 100
        /// Warp-style strip under the terminal showing the current folder.
        var showPathBar = true

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            theme = c.get(.theme, f.theme)
            fontName = c.get(.fontName, f.fontName)
            fontSize = c.get(.fontSize, f.fontSize)
            cursorStyle = c.get(.cursorStyle, f.cursorStyle)
            cursorBlink = c.get(.cursorBlink, f.cursorBlink)
            tabLayout = c.get(.tabLayout, f.tabLayout)
            sidebarWidth = c.get(.sidebarWidth, f.sidebarWidth)
            windowOpacity = c.get(.windowOpacity, f.windowOpacity)
            showPathBar = c.get(.showPathBar, f.showPathBar)
        }
    }
    struct HotkeyWindow: Codable, Equatable {
        var enabled = true
        var pinPosition: PinPosition = .right
        var widthPercent: Double = 50
        var heightPercent: Double = 100
        var autohideOnBlur = false
        var alwaysOnTop = true
        var showOnActiveScreen = true

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            enabled = c.get(.enabled, f.enabled)
            pinPosition = c.get(.pinPosition, f.pinPosition)
            widthPercent = c.get(.widthPercent, f.widthPercent)
            heightPercent = c.get(.heightPercent, f.heightPercent)
            autohideOnBlur = c.get(.autohideOnBlur, f.autohideOnBlur)
            alwaysOnTop = c.get(.alwaysOnTop, f.alwaysOnTop)
            showOnActiveScreen = c.get(.showOnActiveScreen, f.showOnActiveScreen)
        }
    }
    struct Voice: Codable, Equatable {
        var enabled = true
        var key: VoiceKey = .fn
        var localeIdentifier = "en-US"
        var streamFinalsLive = true     // finalized phrases go into the terminal while you keep talking
        var submitOnRelease = false     // press Return for you when you let go of the key
        var minimumHoldMilliseconds = 250

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            enabled = c.get(.enabled, f.enabled)
            key = c.get(.key, f.key)
            localeIdentifier = c.get(.localeIdentifier, f.localeIdentifier)
            streamFinalsLive = c.get(.streamFinalsLive, f.streamFinalsLive)
            submitOnRelease = c.get(.submitOnRelease, f.submitOnRelease)
            minimumHoldMilliseconds = c.get(.minimumHoldMilliseconds, f.minimumHoldMilliseconds)
        }
    }
    struct Input: Codable, Equatable {
        var richInputEnabled = false
        var richInputMaxLines = 8

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            richInputEnabled = c.get(.richInputEnabled, f.richInputEnabled)
            richInputMaxLines = c.get(.richInputMaxLines, f.richInputMaxLines)
        }
    }
    struct Terminal: Codable, Equatable {
        var copyOnSelect = true
        var clipboardAccess: ClipboardAccess = .deny
        var audibleBell = false
        var mouseReporting = true
        var optionIsMeta = false
        var claudeCommand = "claude"
        /// Warp-style: the first prompt sits at the bottom of the window and output grows upward.
        var promptAtBottom = true
        /// Warp-style: no "user@host dir %" text, just the cursor inside the input block.
        var hidePrompt = true
        /// Warp-style suggestions while typing at a zsh prompt: history, commands, folders and files.
        var autocomplete = true
        /// Simple: Claude's tool calls are folded rows you can open. Detailed: everything, as Claude Code prints it.
        var toolCalls: ToolCallView = .simple

        init() {}
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
            copyOnSelect = c.get(.copyOnSelect, f.copyOnSelect)
            clipboardAccess = c.get(.clipboardAccess, f.clipboardAccess)
            audibleBell = c.get(.audibleBell, f.audibleBell)
            mouseReporting = c.get(.mouseReporting, f.mouseReporting)
            optionIsMeta = c.get(.optionIsMeta, f.optionIsMeta)
            claudeCommand = c.get(.claudeCommand, f.claudeCommand)
            promptAtBottom = c.get(.promptAtBottom, f.promptAtBottom)
            hidePrompt = c.get(.hidePrompt, f.hidePrompt)
            autocomplete = c.get(.autocomplete, f.autocomplete)
            toolCalls = c.get(.toolCalls, f.toolCalls)
        }
    }

    var general = General()
    var appearance = Appearance()
    var hotkeyWindow = HotkeyWindow()
    var voice = Voice()
    var input = Input()
    var terminal = Terminal()

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self); let f = Self()
        general = c.get(.general, f.general)
        appearance = c.get(.appearance, f.appearance)
        hotkeyWindow = c.get(.hotkeyWindow, f.hotkeyWindow)
        voice = c.get(.voice, f.voice)
        input = c.get(.input, f.input)
        terminal = c.get(.terminal, f.terminal)
    }
}

extension Notification.Name {
    static let bridgeSettingsChanged = Notification.Name("ca.ugomedia.bridge.settingsChanged")
    static let bridgeKeybindingsChanged = Notification.Name("ca.ugomedia.bridge.keybindingsChanged")
}

@MainActor
@Observable
final class SettingsStore {
    static let shared = SettingsStore()

    var settings: BridgeSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            NotificationCenter.default.post(name: .bridgeSettingsChanged, object: nil)
        }
    }

    private init() {
        settings = Self.load()
        if !FileManager.default.fileExists(atPath: BridgePaths.settingsFile.path) { save() }
    }

    private static func load() -> BridgeSettings {
        guard let data = try? Data(contentsOf: BridgePaths.settingsFile),
              let s = try? JSONDecoder().decode(BridgeSettings.self, from: data) else { return BridgeSettings() }
        return s
    }

    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(settings) { try? data.write(to: BridgePaths.settingsFile, options: .atomic) }
    }

    func reloadFromDisk() { settings = Self.load() }
}
