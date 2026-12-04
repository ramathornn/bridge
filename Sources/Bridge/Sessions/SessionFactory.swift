import Foundation

@MainActor
enum SessionFactory {
    static var loginShell: String {
        let env = ProcessInfo.processInfo.environment
        if let s = env["SHELL"], !s.isEmpty { return s }
        return "/bin/zsh"
    }

    static func shell(_ settings: BridgeSettings) -> String {
        let s = settings.general.defaultShell.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? loginShell : s
    }

    static func startingDirectory(_ settings: BridgeSettings, previous: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        switch settings.general.workingDirectoryMode {
        case .home: return home
        case .custom:
            let p = (settings.general.customWorkingDirectory as NSString).expandingTildeInPath
            return FileManager.default.fileExists(atPath: p) ? p : home
        case .previousSession:
            if let previous, FileManager.default.fileExists(atPath: previous) { return previous }
            // No current tab to inherit from (first tab, new window): fall back to the custom folder, then home.
            let p = (settings.general.customWorkingDirectory as NSString).expandingTildeInPath
            return !p.isEmpty && FileManager.default.fileExists(atPath: p) ? p : home
        }
    }

    /// Creates a session running the login shell, optionally typing a command (e.g. `claude`) once the prompt is up.
    static func make(settings: BridgeSettings, cwd: String?, command: String? = nil) -> Session {
        let surface = TerminalSurface(settings: settings)
        let session = Session(surface: surface)
        session.cwd = cwd
        surface.launch(shell: shell(settings), cwd: cwd, thenType: command,
                       promptPadding: settings.appearance.showPathBar ? PaddedSurface.promptPadRows : 0,
                       hidePrompt: settings.terminal.hidePrompt)
        return session
    }
}
