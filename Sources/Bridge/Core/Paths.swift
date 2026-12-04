import Foundation

enum BridgePaths {
    static let appSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Bridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static var settingsFile: URL { appSupport.appendingPathComponent("settings.json") }
    static var keybindingsFile: URL { appSupport.appendingPathComponent("keybindings.json") }
    static var workspaceFile: URL { appSupport.appendingPathComponent("workspace.json") }
    static var hotkeyWorkspaceFile: URL { appSupport.appendingPathComponent("hotkey-workspace.json") }
    static var closedChatsFile: URL { appSupport.appendingPathComponent("closed-chats.json") }
}

enum BridgeBrand {
    static let appName = "Bridge"
    static let vendor = "UGO Media"
    static let website = URL(string: "https://ugomedia.ca")!
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}
