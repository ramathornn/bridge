import AppKit
import SwiftUI
import Observation

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, appearance, terminal, hotkey, voice, keyboard, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "General"; case .appearance: return "Appearance"; case .terminal: return "Terminal"
        case .hotkey: return "Hotkey Window"; case .voice: return "Voice"; case .keyboard: return "Keyboard"; case .about: return "About"
        }
    }
    var icon: String {
        switch self {
        case .general: return "gearshape"; case .appearance: return "paintbrush"; case .terminal: return "terminal"
        case .hotkey: return "rectangle.righthalf.inset.filled"; case .voice: return "mic"; case .keyboard: return "keyboard"; case .about: return "info.circle"
        }
    }
}

@MainActor
@Observable
final class SettingsWindowModel {
    var selected: SettingsTab = .general
}

@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()
    let model = SettingsWindowModel()

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 580),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = false
        window.title = "\(BridgeBrand.appName) Settings"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.contentViewController = NSHostingController(rootView: SettingsView(model: model))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(tab: SettingsTab?) {
        if let tab { model.selected = tab }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    @Bindable var model: SettingsWindowModel
    @Bindable var store = SettingsStore.shared

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $model.selected) { tab in
                Label(tab.title, systemImage: tab.icon).tag(tab)
            }
            .navigationSplitViewColumnWidth(170)
            .listStyle(.sidebar)
        } detail: {
            Group {
                switch model.selected {
                case .general: GeneralSettings(s: $store.settings.general)
                case .appearance: AppearanceSettings(s: $store.settings.appearance)
                case .terminal: TerminalSettings(s: $store.settings.terminal, general: $store.settings.general)
                case .hotkey: HotkeySettings(s: $store.settings.hotkeyWindow)
                case .voice: VoiceSettings(s: $store.settings.voice)
                case .keyboard: KeyboardSettings()
                case .about: ScrollView { AboutView() }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(model.selected.title)
            .frame(minWidth: 480)
        }
        .frame(minWidth: 720, minHeight: 520)
    }
}

private struct GeneralSettings: View {
    @Binding var s: BridgeSettings.General
    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Restore tabs on launch", isOn: $s.restoreSessionsOnLaunch)
                Toggle("Launch Bridge at login", isOn: $s.launchAtLogin)
                Toggle("Confirm before quitting with running sessions", isOn: $s.confirmBeforeQuit)
                Toggle("Quit when all windows are closed", isOn: $s.quitWhenAllWindowsClosed)
            }
            Section("Sessions") {
                TextField("Shell (empty = login shell)", text: $s.defaultShell, prompt: Text(SessionFactory.loginShell))
                Picker("Working directory for new tabs", selection: $s.workingDirectoryMode) {
                    Text("Previous tab's directory").tag(WorkingDirectoryMode.previousSession)
                    Text("Home").tag(WorkingDirectoryMode.home)
                    Text("Custom").tag(WorkingDirectoryMode.custom)
                }
                if s.workingDirectoryMode == .custom {
                    TextField("Custom directory", text: $s.customWorkingDirectory, prompt: Text("~/Desktop/ugo"))
                }
                Picker("New tab placement", selection: $s.newTabPlacement) {
                    Text("After current tab").tag(NewTabPlacement.afterCurrent)
                    Text("At the end").tag(NewTabPlacement.end)
                }
                Stepper("Scrollback lines: \(s.scrollbackLines)", value: $s.scrollbackLines, in: 1000...1_000_000, step: 5000)
            }
        }
    }
}

private struct AppearanceSettings: View {
    @Binding var s: BridgeSettings.Appearance
    var body: some View {
        Form {
            Section("Theme") {
                Picker("Theme", selection: $s.theme) {
                    Text("Light").tag(ThemeMode.light); Text("Dark").tag(ThemeMode.dark); Text("Match system").tag(ThemeMode.system)
                }.pickerStyle(.segmented)
                Slider(value: $s.windowOpacity, in: 50...100, step: 5) { Text("Window opacity: \(Int(s.windowOpacity))%") }
            }
            Section("Text") {
                TextField("Font", text: $s.fontName)
                Stepper("Font size: \(Int(s.fontSize)) px", value: $s.fontSize, in: 8...40)
                Picker("Cursor", selection: $s.cursorStyle) {
                    Text("Bar").tag(CursorStyleSetting.bar); Text("Block").tag(CursorStyleSetting.block); Text("Underline").tag(CursorStyleSetting.underline)
                }.pickerStyle(.segmented)
                Toggle("Blinking cursor", isOn: $s.cursorBlink)
            }
            Section("Tabs") {
                Toggle("Show current folder bar under the terminal", isOn: $s.showPathBar)
                Picker("Tab layout", selection: $s.tabLayout) {
                    Text("Top").tag(TabLayout.top); Text("Left sidebar").tag(TabLayout.left)
                }.pickerStyle(.segmented)
                if s.tabLayout == .left {
                    Slider(value: $s.sidebarWidth, in: 160...360, step: 10) { Text("Sidebar width: \(Int(s.sidebarWidth)) px") }
                }
            }
        }
    }
}

private struct TerminalSettings: View {
    @Binding var s: BridgeSettings.Terminal
    @Binding var general: BridgeSettings.General
    var body: some View {
        Form {
            Section("Behaviour") {
                Toggle("Copy on select", isOn: $s.copyOnSelect)
                Toggle("Mouse reporting", isOn: $s.mouseReporting)
                Toggle("Option key sends Meta (Esc prefix)", isOn: $s.optionIsMeta)
                Toggle("Audible bell", isOn: $s.audibleBell)
                Toggle("Start prompt at the bottom (like Warp)", isOn: $s.promptAtBottom)
                Toggle("Hide the shell prompt text (just a cursor, like Warp)", isOn: $s.hidePrompt)
                Toggle("Suggest history, commands and paths while typing (like Warp)", isOn: $s.autocomplete)
            }
            Section("Claude Code") {
                Picker("Tool calls", selection: $s.toolCalls) {
                    Text("Simple").tag(ToolCallView.simple); Text("Detailed").tag(ToolCallView.detailed)
                }.pickerStyle(.segmented)
                Text("Simple folds commands, file reads and edits into rows you can open. Detailed shows everything as Claude Code prints it. ⇧⌘O switches.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Command for new Claude sessions", text: $s.claudeCommand, prompt: Text("claude"))
                Text("⇧⌘A opens a tab and runs this. Add flags here, e.g. `claude --continue`.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct HotkeySettings: View {
    @Binding var s: BridgeSettings.HotkeyWindow
    var body: some View {
        Form {
            Section {
                Toggle("Enable dedicated hotkey window", isOn: $s.enabled)
                LabeledContent("Shortcut") {
                    Text(Keybindings.shared.combo(for: .toggleHotkeyWindow)?.display ?? "unbound").monospaced()
                }
                Text("Change the shortcut under Keyboard (action “Toggle Hotkey Window”). It works from any app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Placement") {
                Picker("Pin to", selection: $s.pinPosition) {
                    Text("Right").tag(PinPosition.right); Text("Left").tag(PinPosition.left)
                    Text("Top").tag(PinPosition.top); Text("Bottom").tag(PinPosition.bottom)
                }.pickerStyle(.segmented)
                Slider(value: $s.widthPercent, in: 20...100, step: 5) { Text("Width: \(Int(s.widthPercent))%") }
                Slider(value: $s.heightPercent, in: 20...100, step: 5) { Text("Height: \(Int(s.heightPercent))%") }
                Toggle("Show on the screen the mouse is on", isOn: $s.showOnActiveScreen)
            }
            Section("Behaviour") {
                Toggle("Always on top of other windows", isOn: $s.alwaysOnTop)
                Toggle("Hide when it loses focus", isOn: $s.autohideOnBlur)
            }
        }
    }
}

private struct VoiceSettings: View {
    @Binding var s: BridgeSettings.Voice
    var body: some View {
        Form {
            Section("Push to talk") {
                Toggle("Enable voice input", isOn: $s.enabled)
                Picker("Hold key", selection: $s.key) {
                    ForEach(VoiceKey.allCases, id: \.self) { Text(ModifierHoldMonitor.displayName($0)).tag($0) }
                }
                TextField("Language (locale)", text: $s.localeIdentifier, prompt: Text("en-US"))
            }
            Section("Behaviour") {
                Toggle("Stream finished phrases into the terminal while talking", isOn: $s.streamFinalsLive)
                Toggle("Press Return for me when I release the key", isOn: $s.submitOnRelease)
                Stepper("Ignore taps shorter than \(s.minimumHoldMilliseconds) ms", value: $s.minimumHoldMilliseconds, in: 50...1000, step: 50)
            }
            Section {
                Text("Transcription runs on-device with Apple's speech models. The first use downloads the language assets.")
                    .font(.caption).foregroundStyle(.secondary)
                if s.key == .fn {
                    Text("Tip: set System Settings › Keyboard › “Press 🌐 key to” → Do Nothing, so macOS doesn't open Emoji or Dictation when you hold Fn.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct KeyboardSettings: View {
    @State private var drafts: [BridgeAction: String] = [:]
    @State private var reloadToken = 0

    var body: some View {
        Form {
            Section {
                Text("Edit a shortcut and press Return. Format: `shift+cmd+t`, `ctrl+g`, `cmd+]`. Leave empty to unbind.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Open keybindings.json") { NSWorkspace.shared.open(BridgePaths.keybindingsFile) }
                    Button("Reload from file") { Keybindings.shared.reload(); drafts = [:]; reloadToken += 1 }
                    Button("Reset to defaults") { Keybindings.shared.resetToDefaults(); drafts = [:]; reloadToken += 1 }
                }
            }
            Section("Shortcuts") {
                ForEach(Keybindings.shared.bindings) { b in
                    HStack {
                        Text(b.action.title)
                        if b.action.isGlobal { Text("global").font(.caption2).foregroundStyle(.secondary) }
                        Spacer()
                        TextField("unbound", text: Binding(
                            get: { drafts[b.action] ?? b.keys },
                            set: { drafts[b.action] = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .monospaced()
                        .frame(width: 150)
                        .onSubmit { commit(b.action) }
                        Text(KeyCombo.parse(drafts[b.action] ?? b.keys)?.display ?? (b.keys.isEmpty ? "" : "?"))
                            .foregroundStyle(.secondary).frame(width: 70, alignment: .trailing)
                    }
                }
            }
            .id(reloadToken)
        }
    }

    private func commit(_ action: BridgeAction) {
        guard let value = drafts[action] else { return }
        let trimmed = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard trimmed.isEmpty || KeyCombo.parse(trimmed) != nil else { return }
        Keybindings.shared.set(trimmed, for: action)
        drafts[action] = nil
    }
}

private struct AboutView: View {
    @State private var memoryMB: Double = MemoryStats.residentMB()
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 4) {
                    Text(BridgeBrand.appName).font(.system(size: 26, weight: .bold))
                    Text("Agent manager for Claude Code · version \(BridgeBrand.version)").foregroundStyle(.secondary)
                    Text("A \(BridgeBrand.vendor) product").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            LabeledContent("Memory in use") { Text(String(format: "%.0f MB", memoryMB)).monospacedDigit() }
            LabeledContent("Terminal engine") { Text("SwiftTerm (swappable)") }
            LabeledContent("Config folder") {
                Button(BridgePaths.appSupport.path) { NSWorkspace.shared.open(BridgePaths.appSupport) }.buttonStyle(.link)
            }
            Divider()
            Link("ugomedia.ca", destination: BridgeBrand.website)
            Text("© 2026 \(BridgeBrand.vendor). Built for running many Claude sessions at once without the bloat.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .onReceive(timer) { _ in memoryMB = MemoryStats.residentMB() }
    }
}

enum MemoryStats {
    static func residentMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}
