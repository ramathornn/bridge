import Foundation

/// Watches the config folder so hand-edits to settings.json / keybindings.json apply live.
/// Files are written atomically (replace), so we watch the directory rather than the file.
@MainActor
final class ConfigWatcher {
    static let shared = ConfigWatcher()
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var pending: DispatchWorkItem?
    private var lastSettings = Data()
    private var lastKeybindings = Data()

    func start() {
        let dir = BridgePaths.appSupport
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        lastSettings = (try? Data(contentsOf: BridgePaths.settingsFile)) ?? Data()
        lastKeybindings = (try? Data(contentsOf: BridgePaths.keybindingsFile)) ?? Data()
        fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }
        src.setCancelHandler { [fd] in close(fd) }
        src.resume()
        source = src
    }

    private func scheduleCheck() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.check() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func check() {
        let settings = (try? Data(contentsOf: BridgePaths.settingsFile)) ?? Data()
        if settings != lastSettings {
            lastSettings = settings
            SettingsStore.shared.reloadFromDisk()
        }
        let keys = (try? Data(contentsOf: BridgePaths.keybindingsFile)) ?? Data()
        if keys != lastKeybindings {
            lastKeybindings = keys
            Keybindings.shared.reload()
        }
    }
}
