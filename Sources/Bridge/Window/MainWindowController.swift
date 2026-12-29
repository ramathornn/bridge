import AppKit
import SwiftUI

@MainActor
@Observable
final class WindowChromeState {
    var layout: TabLayout = .top
    var pinned = false
    var isHotkeyWindow = false
    var sidebarWidth: Double = 230
    /// Tab or folder whose title is being edited inline.
    var editingTabID: UUID?
    /// Whether the activity panel is showing beside the terminal.
    var activityOpen = false
    /// Whether the closed-chats history sidebar is showing.
    var historyOpen = false
}

@MainActor
class MainWindowController: NSWindowController, NSWindowDelegate, TerminalSurfaceDelegate {
    let workspace = Workspace()
    let chrome = WindowChromeState()
    let workspaceFile: URL?
    var onClose: (() -> Void)?
    var isHotkeyWindow: Bool { false }

    private let rootView = NSView()
    private var chromeHost: NSHostingView<ChromeView>!
    private let paneContainer = NSView()
    private let richInput = RichInputView()
    private var activityHost: NSHostingView<ActivityPanel>!
    private var activityWidth: NSLayoutConstraint!
    private var activityTick = 0
    private var historyHost: NSHostingView<HistoryPanel>!
    private var historyWidth: NSLayoutConstraint!
    private var richInputVisible = false
    private var richInputCollapsed: NSLayoutConstraint!
    private var layoutConstraints: [NSLayoutConstraint] = []
    private var statusTimer: Timer?
    private var sessionBySurface: [ObjectIdentifier: Session] = [:]
    private var restoredFromDisk = false
    private var persistTick = 0

    init(workspaceFile: URL?, restore: Bool, createInitialTab: Bool = true) {
        self.workspaceFile = workspaceFile
        let window = BridgeWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 720, height: 420)
        window.titlebarSeparatorStyle = .none
        window.tabbingMode = .disallowed
        window.title = BridgeBrand.appName
        window.center()
        super.init(window: window)
        window.delegate = self
        configureWindow(window)
        buildViews()

        if restore, let file = workspaceFile, restoreWorkspace(from: file) {
            restoredFromDisk = true
        } else if createInitialTab {
            addTab(command: nil)
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickStatus()
                self?.tickActivity()
                // Snapshot every 15s so a `kill`/crash (which skips applicationShouldTerminate) still restores.
                self?.persistTick += 1
                if let self, self.persistTick % 30 == 0 { self.persist() }
                if let self, self.persistTick % 10 == 0 { self.workspace.allSessions.forEach { $0.trackClaude() } }
            }
        }
        applySettings()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Subclasses adjust window level/behaviour here.
    func configureWindow(_ window: NSWindow) {
        window.setFrameAutosaveName("BridgeMainWindow")
    }

    // MARK: - Views

    private func buildViews() {
        guard let window else { return }
        // The window frame must drive the content size, never the other way round (otherwise the
        // sidebar's intrinsic height shrinks the window when switching layouts).
        rootView.autoresizingMask = [.width, .height]
        paneContainer.translatesAutoresizingMaskIntoConstraints = false
        richInput.translatesAutoresizingMaskIntoConstraints = false
        richInput.isHidden = true
        richInput.onSend = { [weak self] text in
            guard let self, let s = self.activeSession else { return }
            s.surface.insertText(text)
            s.surface.submit()
        }
        richInput.onDismiss = { [weak self] in self?.setRichInput(visible: false) }
        richInputCollapsed = richInput.heightAnchor.constraint(equalToConstant: 0)
        richInputCollapsed.isActive = true

        chrome.isHotkeyWindow = isHotkeyWindow
        let host = ChromeHostingView(rootView: makeChromeView())
        host.isOverTabRow = { [weak self] p in self?.isOverTabRow(windowPoint: p) ?? false }
        chromeHost = host
        (window as? BridgeWindow)?.isOverTabRow = host.isOverTabRow
        chromeHost.translatesAutoresizingMaskIntoConstraints = false
        chromeHost.safeAreaRegions = []
        chromeHost.setContentHuggingPriority(.defaultLow, for: .vertical)
        chromeHost.setContentHuggingPriority(.defaultLow, for: .horizontal)
        chromeHost.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        chromeHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        chrome.activityOpen = UserDefaults.standard.bool(forKey: Self.activityOpenKey)
        activityHost = NSHostingView(rootView: ActivityPanel(
            workspace: workspace,
            onAsk: { [weak self] text in self?.askAbout(text) },
            onClose: { [weak self] in self?.setActivity(open: false) }))
        activityHost.translatesAutoresizingMaskIntoConstraints = false
        activityHost.safeAreaRegions = []
        activityHost.sizingOptions = []
        activityHost.isHidden = !chrome.activityOpen
        activityWidth = activityHost.widthAnchor.constraint(equalToConstant: chrome.activityOpen ? ActivityPanel.width : 0)
        activityWidth.isActive = true

        historyHost = NSHostingView(rootView: HistoryPanel(
            onResume: { [weak self] chat in self?.resume(chat) },
            onClose: { [weak self] in self?.setHistory(open: false) }))
        historyHost.translatesAutoresizingMaskIntoConstraints = false
        historyHost.safeAreaRegions = []
        historyHost.sizingOptions = []
        historyHost.isHidden = true
        historyWidth = historyHost.widthAnchor.constraint(equalToConstant: 0)
        historyWidth.isActive = true

        rootView.addSubview(chromeHost)
        rootView.addSubview(historyHost)
        rootView.addSubview(paneContainer)
        rootView.addSubview(activityHost)
        rootView.addSubview(richInput)
        window.contentView = rootView
        (window as? BridgeWindow)?.installHoverTracking()
        relayout()
    }

    private func makeChromeView() -> ChromeView {
        ChromeView(workspace: workspace, state: chrome, actions: ChromeActions(
            select: { [weak self] tab in self?.select(tab) },
            close: { [weak self] tab in self?.close(tab) },
            newTab: { [weak self] in self?.addTab(command: nil) },
            newClaude: { [weak self] in self?.addTab(command: SettingsStore.shared.settings.terminal.claudeCommand) },
            rename: { [weak self] tab in self?.chrome.editingTabID = tab.id },
            setTitle: { [weak self] tab, title in
                guard let self else { return }
                tab.customTitle = title
                self.chrome.editingTabID = nil
                self.persist()
                self.focusActive()
            },
            move: { [weak self] tab, row in self?.workspace.move(tab, toRow: row) },
            newFolder: { [weak self] tab in self?.newFolder(wrapping: tab) },
            moveToFolder: { [weak self] tab, folder in self?.move(tab, into: folder) },
            toggleFolder: { [weak self] folder in self?.toggleFolder(folder) },
            renameFolder: { [weak self] folder in self?.chrome.editingTabID = folder.id },
            setFolderName: { [weak self] folder, name in
                guard let self else { return }
                folder.name = name
                self.chrome.editingTabID = nil
                self.persist()
                self.focusActive()
            },
            ungroup: { [weak self] folder in self?.workspace.ungroup(folder); self?.persist() },
            closeFolder: { [weak self] folder in self?.closeFolder(folder) },
            newTabInFolder: { [weak self] folder in self?.addTab(command: nil, folder: folder) },
            moveFolder: { [weak self] folder, row in self?.workspace.move(folder, toRow: row) },
            folderDragEnded: { [weak self] _ in self?.persist() },
            togglePin: { [weak self] in self?.togglePin() },
            toggleLayout: { [weak self] in (NSApp.delegate as? AppDelegate)?.perform(.toggleTabLayout) },
            toggleActivity: { [weak self] in self?.perform(.toggleActivity) },
            toggleHistory: { [weak self] in guard let self else { return }; self.setHistory(open: !self.chrome.historyOpen) },
            openSettings: { SettingsWindowController.shared.show(tab: nil) },
            dragMoved: { [weak self] tab, p in self?.tabDragMoved(tab, at: p) },
            dragEnded: { [weak self] tab, p in self?.tabDragEnded(tab, at: p) }
        ))
    }

    private func relayout() {
        NSLayoutConstraint.deactivate(layoutConstraints)
        layoutConstraints.removeAll()
        let r = rootView
        switch chrome.layout {
        case .top:
            layoutConstraints = [
                chromeHost.topAnchor.constraint(equalTo: r.topAnchor),
                chromeHost.leadingAnchor.constraint(equalTo: r.leadingAnchor),
                chromeHost.trailingAnchor.constraint(equalTo: r.trailingAnchor),
                chromeHost.heightAnchor.constraint(equalToConstant: TabStripMetrics.barHeight),
                historyHost.topAnchor.constraint(equalTo: chromeHost.bottomAnchor),
                historyHost.leadingAnchor.constraint(equalTo: r.leadingAnchor),
                paneContainer.topAnchor.constraint(equalTo: chromeHost.bottomAnchor),
                paneContainer.leadingAnchor.constraint(equalTo: historyHost.trailingAnchor),
                paneContainer.trailingAnchor.constraint(equalTo: activityHost.leadingAnchor),
                richInput.topAnchor.constraint(equalTo: paneContainer.bottomAnchor),
                richInput.leadingAnchor.constraint(equalTo: historyHost.trailingAnchor),
                richInput.trailingAnchor.constraint(equalTo: activityHost.leadingAnchor),
                richInput.bottomAnchor.constraint(equalTo: r.bottomAnchor),
            ]
        case .left:
            layoutConstraints = [
                chromeHost.topAnchor.constraint(equalTo: r.topAnchor),
                chromeHost.leadingAnchor.constraint(equalTo: r.leadingAnchor),
                chromeHost.bottomAnchor.constraint(equalTo: r.bottomAnchor),
                chromeHost.widthAnchor.constraint(equalToConstant: chrome.sidebarWidth),
                historyHost.topAnchor.constraint(equalTo: r.topAnchor),
                historyHost.leadingAnchor.constraint(equalTo: chromeHost.trailingAnchor),
                paneContainer.topAnchor.constraint(equalTo: r.topAnchor),
                paneContainer.leadingAnchor.constraint(equalTo: historyHost.trailingAnchor),
                paneContainer.trailingAnchor.constraint(equalTo: activityHost.leadingAnchor),
                richInput.topAnchor.constraint(equalTo: paneContainer.bottomAnchor),
                richInput.leadingAnchor.constraint(equalTo: historyHost.trailingAnchor),
                richInput.trailingAnchor.constraint(equalTo: activityHost.leadingAnchor),
                richInput.bottomAnchor.constraint(equalTo: r.bottomAnchor),
            ]
        }
        layoutConstraints += [
            activityHost.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            activityHost.trailingAnchor.constraint(equalTo: r.trailingAnchor),
            activityHost.bottomAnchor.constraint(equalTo: r.bottomAnchor),
            historyHost.bottomAnchor.constraint(equalTo: r.bottomAnchor),
        ]
        NSLayoutConstraint.activate(layoutConstraints)
    }

    func applySettings() {
        let s = SettingsStore.shared.settings
        let layoutChanged = chrome.layout != s.appearance.tabLayout || chrome.sidebarWidth != s.appearance.sidebarWidth
        chrome.layout = s.appearance.tabLayout
        chrome.sidebarWidth = s.appearance.sidebarWidth
        if layoutChanged { relayout() }
        window?.alphaValue = CGFloat(max(20, min(100, s.appearance.windowOpacity)) / 100)
        for session in workspace.allSessions {
            session.surface.applyAppearance(s)
        }
        richInput.maxLines = s.input.richInputMaxLines
        if !s.input.richInputEnabled, richInputVisible { setRichInput(visible: false) }
    }

    // MARK: - Tabs

    var activeSession: Session? { workspace.selectedTab?.activeSession }

    /// `folder` puts the tab at the end of that folder; `append` forces the end of the strip regardless of placement setting.
    @discardableResult
    func addTab(command: String?, cwd: String? = nil, customTitle: String? = nil, select: Bool = true,
                folder: TabFolder? = nil, append: Bool = false) -> Tab {
        let s = SettingsStore.shared.settings
        let dir = cwd ?? SessionFactory.startingDirectory(s, previous: activeSession?.cwd)
        let session = SessionFactory.make(settings: s, cwd: dir, command: command)
        register(session)
        let tab = Tab(session: session)
        tab.customTitle = customTitle
        if let folder {
            folder.tabs.append(tab)
            folder.collapsed = false
        } else if !append, s.general.newTabPlacement == .afterCurrent, let cur = workspace.selectedTab {
            workspace.insert(tab, after: cur)
        } else {
            workspace.append(tab)
        }
        if select { self.select(tab) }
        persist()
        return tab
    }

    func select(_ tab: Tab) {
        workspace.selectedTab = tab
        if let f = workspace.folder(of: tab), f.collapsed { f.collapsed = false }
        showTree(for: tab)
        focusActive()
        refreshActivity()
        for s in tab.sessions where s.status == .attention { s.status = .idle }
        persist()
    }

    func close(_ tab: Tab) {
        let running = tab.sessions.compactMap { $0.surface.foregroundProgram }
        if !running.isEmpty, !confirmClose(programs: running) { return }
        forceClose(tab)
    }

    private func confirmClose(programs: [String], what: String = "this tab") -> Bool {
        let alert = NSAlert()
        let list = Array(Set(programs)).sorted().joined(separator: ", ")
        alert.messageText = "Close \(what)?"
        alert.informativeText = "\(list) is still running here. Closing will end it."
        let closeButton = alert.addButton(withTitle: "Close")
        closeButton.keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = closeButton
        // Return confirms and Esc cancels even if the alert panel doesn't take key focus from the terminal.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard NSApp.modalWindow === alert.window,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
            switch event.keyCode {
            case 36, 76: NSApp.stopModal(withCode: .alertFirstButtonReturn); return nil   // return, enter
            case 53: NSApp.stopModal(withCode: .alertSecondButtonReturn); return nil      // esc
            default: return event
            }
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { alert.window.makeKeyAndOrderFront(nil) }
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Folders

    func newFolder(wrapping tab: Tab) {
        let folder = workspace.wrapInFolder(tab, name: workspace.uniqueFolderName())
        chrome.editingTabID = folder.id
        persist()
    }

    func move(_ tab: Tab, into folder: TabFolder?) {
        workspace.move(tab, to: folder)
        folder?.collapsed = false
        persist()
    }

    /// Collapsing a folder that holds the selected tab switches to the nearest tab outside it, when there is one.
    func toggleFolder(_ folder: TabFolder) {
        folder.collapsed.toggle()
        if folder.collapsed, let sel = workspace.selectedTab, folder.tabs.contains(where: { $0 === sel }) {
            let all = workspace.tabs
            let outside = all.filter { t in !folder.tabs.contains { $0 === t } }
            if !outside.isEmpty, let i = all.firstIndex(where: { $0 === sel }) {
                let after = all[(i + 1)...].first { t in outside.contains { $0 === t } }
                let before = all[..<i].last { t in outside.contains { $0 === t } }
                if let next = after ?? before { select(next) }
            }
        }
        persist()
    }

    func closeFolder(_ folder: TabFolder) {
        let running = folder.tabs.flatMap { $0.sessions }.compactMap { $0.surface.foregroundProgram }
        if !running.isEmpty, !confirmClose(programs: running, what: "this folder") { return }
        for tab in folder.tabs { forceClose(tab) }
    }

    private func forceClose(_ tab: Tab) {
        recordClosedChat(tab)
        for s in tab.sessions { s.surface.terminate() }
        removeFromWorkspace(tab)
    }

    /// Takes `tab` out of this window's workspace without touching its sessions. Closes the window if it was the last tab.
    private func removeFromWorkspace(_ tab: Tab) {
        for s in tab.sessions { unregister(s) }
        guard let idx = workspace.index(of: tab) else { return }
        workspace.remove(tab)
        for s in tab.sessions { s.surface.removeFromSuperview() }
        if workspace.tabs.isEmpty {
            if isHotkeyWindow { addTab(command: nil); window?.orderOut(nil) } else { window?.close() }
            return
        }
        if workspace.selectedTabID == tab.id || workspace.selectedTab == nil {
            select(workspace.tabs[min(idx, workspace.tabs.count - 1)])
        }
        persist()
    }

    // MARK: - Tab tear-out / docking

    /// Detaches `tab` (sessions keep running) so another window can adopt it.
    func detach(_ tab: Tab) -> Tab {
        // The hotkey window never closes: when its last tab leaves, a fresh one takes its place.
        if isHotkeyWindow, workspace.tabs.count == 1 { addTab(command: nil, select: false) }
        paneContainer.subviews.forEach { $0.removeFromSuperview() }
        removeFromWorkspace(tab)
        return tab
    }

    /// Adds a tab that came from another window, at strip row `row` (end of strip when nil).
    func adopt(_ tab: Tab, at row: Int? = nil) {
        for s in tab.sessions {
            register(s)
            s.surface.applyAppearance(SettingsStore.shared.settings)
        }
        if let row {
            let target = workspace.insertionTarget(forRow: row)
            workspace.insert(tab, in: target.folder, at: target.index)
        } else {
            workspace.append(tab)
        }
        select(tab)
    }

    /// Which strip row a tab dropped at screen point `p` should land before.
    func dropIndex(for p: NSPoint) -> Int {
        guard let window else { return workspace.rows.count }
        let count = workspace.rows.count
        switch chrome.layout {
        case .top:
            let x = p.x - window.frame.minX - TabStripMetrics.tabsLeading
            let slot = TabStripMetrics.topSlot(count: count, width: window.frame.width)
            return max(0, min(count, Int((x / slot).rounded())))
        case .left:
            let y = window.frame.maxY - p.y - 58
            return max(0, min(count, Int((y / TabStripMetrics.sideSlot).rounded())))
        }
    }

    /// Whether a point in window coordinates is on a tab or folder row of the strip (where a drag reorders
    /// or tears out a tab and must never move the window).
    func isOverTabRow(windowPoint p: NSPoint) -> Bool {
        guard let window else { return false }
        let count = CGFloat(workspace.rows.count)
        let fromTop = window.frame.height - p.y
        switch chrome.layout {
        case .top:
            let slot = TabStripMetrics.topSlot(count: workspace.rows.count, width: window.frame.width)
            let x = p.x - TabStripMetrics.tabsLeading
            let strip = min(count * slot, TabStripMetrics.topStripWidth(width: window.frame.width))
            return fromTop >= 0 && fromTop <= TabStripMetrics.barHeight && x >= 0 && x <= strip
        case .left:
            let y = fromTop - 58
            return p.x >= 0 && p.x <= chrome.sidebarWidth && y >= 0 && y <= count * TabStripMetrics.sideSlot
        }
    }

    private func tabDragMoved(_ tab: Tab, at p: NSPoint) {
        if dropStaysHere(p) { TabDragGhost.shared.hide() } else { TabDragGhost.shared.show(title: tab.title, at: p) }
    }

    /// Whether a tab dropped at screen point `p` stays in this window: the point is on this window and no
    /// other Bridge window (e.g. the always-on-top hotkey window) is covering it there.
    private func dropStaysHere(_ p: NSPoint) -> Bool {
        guard let window, window.frame.contains(p) else { return false }
        guard let app = NSApp.delegate as? AppDelegate else { return true }
        return app.windowController(at: p) === self
    }

    private func tabDragEnded(_ tab: Tab, at p: NSPoint) {
        TabDragGhost.shared.hide()
        workspace.pruneEmptyFolders()
        persist()
        guard !dropStaysHere(p), let app = NSApp.delegate as? AppDelegate else { return }
        if let target = app.windowController(at: p), target !== self {
            let moved = detach(tab)
            target.adopt(moved, at: target.dropIndex(for: p))
            target.window?.makeKeyAndOrderFront(nil)
        } else if workspace.tabs.count > 1 || isHotkeyWindow {
            let moved = detach(tab)
            app.openWindow(adopting: moved, at: p)
        }
    }

    private func togglePin() {
        chrome.pinned.toggle()
        window?.level = chrome.pinned ? .floating : .normal
    }

    // MARK: - History (closed chats)

    private func setHistory(open: Bool) {
        chrome.historyOpen = open
        historyHost.isHidden = !open
        historyWidth.constant = open ? HistoryPanel.width : 0
        focusActive()
    }

    /// Files the tab's Claude chat (running now, or the last one that ran in it) under history.
    private func recordClosedChat(_ tab: Tab) {
        let active = tab.activeSession
        for s in [active] + tab.sessions.filter({ $0 !== active }) {
            s.trackClaude()
            guard let last = s.lastClaude else { continue }
            ClosedChatStore.shared.record(ClosedChat(title: tab.title, customTitle: tab.customTitle, cwd: last.cwd,
                                                     closedAt: Date(), claude: last.resume))
            return
        }
    }

    /// Reopens a closed chat in a new tab, in the folder it ran in, and takes it off the history list.
    private func resume(_ chat: ClosedChat) {
        if let cwd = chat.cwd, !FileManager.default.fileExists(atPath: cwd) {
            let alert = NSAlert()
            alert.messageText = "That folder is gone"
            alert.informativeText = "This chat ran in \((cwd as NSString).abbreviatingWithTildeInPath), which no longer exists, so Claude can't resume it from there."
            alert.runModal()
            return
        }
        addTab(command: chat.claude.command, cwd: chat.cwd, customTitle: chat.customTitle)
        ClosedChatStore.shared.remove(chat.id)
    }

    // MARK: - Activity panel

    private static let activityOpenKey = "activityPanelOpen"

    private func setActivity(open: Bool) {
        chrome.activityOpen = open
        UserDefaults.standard.set(open, forKey: Self.activityOpenKey)
        activityHost.isHidden = !open
        activityWidth.constant = open ? ActivityPanel.width : 0
        if open { refreshActivity() }
        focusActive()
    }

    private func refreshActivity() {
        guard chrome.activityOpen, let s = activeSession else { return }
        s.activity.refresh(surface: s.surface)
    }

    /// Runs on the 0.5s status timer; the open panel re-reads its transcript every 2s.
    private func tickActivity() {
        activityTick += 1
        if activityTick % 4 == 0 { refreshActivity() }
    }

    /// Drops a follow-up question about a line of a tile into the prompt, left unsent so it can be edited.
    private func askAbout(_ text: String) {
        guard let s = activeSession else { return }
        var quote = text.replacingOccurrences(of: "\"", with: "'")
        if quote.count > 240 { quote = String(quote.prefix(240)).trimmingCharacters(in: .whitespaces) + "…" }
        let prompt = "Tell me more about this: \"\(quote)\""
        if richInputVisible { richInput.textView.insertText(prompt, replacementRange: richInput.textView.selectedRange()) }
        else { s.surface.insertText(prompt) }
        focusActive()
    }

    // MARK: - Pane tree rendering

    private func showTree(for tab: Tab) {
        paneContainer.subviews.forEach { $0.removeFromSuperview() }
        let view: NSView
        if let z = tab.zoomedSession, tab.sessions.contains(where: { $0 === z }) {
            z.surface.removeFromSuperview()
            view = PaddedSurface(session: z)
        } else {
            view = buildView(tab.root)
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        paneContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            view.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
        ])
    }

    private func buildView(_ node: PaneNode) -> NSView {
        if let s = node.session {
            s.surface.removeFromSuperview()
            return PaddedSurface(session: s)
        }
        let split = EvenSplitView()
        split.isVertical = node.orientation == .horizontal
        split.dividerStyle = .thin
        for child in node.children {
            let v = buildView(child)
            split.addArrangedSubview(v)
        }
        return split
    }

    private func refreshTree() {
        if let tab = workspace.selectedTab { showTree(for: tab) }
    }

    func focusActive() {
        guard let s = activeSession else { return }
        if richInputVisible { window?.makeFirstResponder(richInput.textView) } else { s.surface.focus() }
    }

    // MARK: - Session registry + status

    private func register(_ session: Session) {
        sessionBySurface[ObjectIdentifier(session.surface)] = session
        session.surface.surfaceDelegate = self
        session.surface.onFocus = { [weak self, weak session] in
            guard let self, let session, let tab = self.workspace.selectedTab, tab.sessions.contains(where: { $0 === session }) else { return }
            tab.activeSession = session
            if session.status == .attention { session.status = .idle }
        }
    }

    private func unregister(_ session: Session) {
        sessionBySurface[ObjectIdentifier(session.surface)] = nil
    }

    private func session(for surface: TerminalSurface) -> Session? { sessionBySurface[ObjectIdentifier(surface)] }

    private func tickStatus() {
        let now = Date()
        for tab in workspace.tabs {
            for s in tab.sessions where s.status == .working {
                if now.timeIntervalSince(s.lastOutput) > 1.2 {
                    let recentlyStarted = now.timeIntervalSince(s.launchedAt) < 3
                    s.status = (!s.outputWhileHidden || recentlyStarted) ? .idle : .attention
                }
            }
        }
    }

    func surfaceDidOutput(_ surface: TerminalSurface) {
        guard let s = session(for: surface) else { return }
        s.lastOutput = Date()
        let onScreen = workspace.selectedTab?.sessions.contains { $0 === s } == true && (window?.isKeyWindow ?? false)
        s.outputWhileHidden = !onScreen
        if s.status == .idle || s.status == .attention {
            s.status = .working
        }
    }

    func surfaceTitleChanged(_ surface: TerminalSurface, title: String) {
        guard let s = session(for: surface) else { return }
        if s.title != title { s.title = title; persist() }
    }

    func surfaceDirectoryChanged(_ surface: TerminalSurface, path: String?) {
        guard let s = session(for: surface) else { return }
        s.cwd = path
        // The zsh hook reports the directory before every prompt, so this doubles as the
        // "a command just finished" signal that keeps the branch chip current.
        s.refreshGit()
    }

    func surfaceProcessExited(_ surface: TerminalSurface, code: Int32?) {
        guard let s = session(for: surface) else { return }
        s.status = .exited
        // Close the pane like a normal terminal would when the shell exits.
        guard let tab = workspace.tabs.first(where: { $0.sessions.contains { $0 === s } }) else { return }
        if tab.remove(s) {
            unregister(s)
            if workspace.selectedTab === tab { refreshTree(); focusActive() }
        } else {
            close(tab)
        }
    }

    // MARK: - Actions

    func perform(_ action: BridgeAction) {
        guard let tab = workspace.selectedTab else {
            if action == .newTab { addTab(command: nil) }
            if action == .newClaudeTab { addTab(command: SettingsStore.shared.settings.terminal.claudeCommand) }
            return
        }
        let tabs = workspace.tabs
        switch action {
        case .newTab: addTab(command: nil)
        case .newClaudeTab: addTab(command: SettingsStore.shared.settings.terminal.claudeCommand)
        case .closeTab:
            let s = tab.activeSession
            if tab.sessions.count > 1 {
                if let prog = s.surface.foregroundProgram, !confirmClose(programs: [prog]) { return }
                s.surface.terminate(); unregister(s)
                _ = tab.remove(s)
                refreshTree(); focusActive(); persist()
            } else {
                close(tab)
            }
        case .nextTab:
            if let i = workspace.index(of: tab) { select(tabs[(i + 1) % tabs.count]) }
        case .previousTab:
            if let i = workspace.index(of: tab) { select(tabs[(i - 1 + tabs.count) % tabs.count]) }
        case .selectTab1, .selectTab2, .selectTab3, .selectTab4, .selectTab5, .selectTab6, .selectTab7, .selectTab8, .selectTab9:
            if let i = action.tabIndex, i < tabs.count { select(tabs[i]) }
        case .splitRight, .splitDown:
            let s = SettingsStore.shared.settings
            let new = SessionFactory.make(settings: s, cwd: tab.activeSession.cwd ?? SessionFactory.startingDirectory(s, previous: nil))
            register(new)
            tab.zoomedSession = nil
            tab.split(tab.activeSession, with: new, orientation: action == .splitRight ? .horizontal : .vertical)
            refreshTree(); focusActive()
        case .nextPane, .previousPane:
            let leaves = tab.sessions
            guard leaves.count > 1, let i = leaves.firstIndex(where: { $0 === tab.activeSession }) else { return }
            let j = action == .nextPane ? (i + 1) % leaves.count : (i - 1 + leaves.count) % leaves.count
            tab.activeSession = leaves[j]
            if tab.zoomedSession != nil { tab.zoomedSession = leaves[j]; refreshTree() }
            focusActive()
        case .togglePaneZoom:
            guard tab.sessions.count > 1 else { return }
            tab.zoomedSession = tab.zoomedSession == nil ? tab.activeSession : nil
            refreshTree(); focusActive()
        case .renameTab: chrome.editingTabID = tab.id
        case .clearTerminal: tab.activeSession.surface.clearScreen()
        case .zoomIn, .zoomOut, .zoomReset:
            // Zoom edits the saved font size, so it sticks for new tabs, other windows and next launch.
            let cur = SettingsStore.shared.settings.appearance.fontSize
            switch action {
            case .zoomIn: SettingsStore.shared.settings.appearance.fontSize = min(cur + 1, 48)
            case .zoomOut: SettingsStore.shared.settings.appearance.fontSize = max(cur - 1, 8)
            default: SettingsStore.shared.settings.appearance.fontSize = BridgeSettings.Appearance().fontSize
            }
        case .togglePinOnTop: togglePin()
        case .toggleActivity: setActivity(open: !chrome.activityOpen)
        case .toggleToolCalls:
            let now = SettingsStore.shared.settings.terminal.toolCalls
            SettingsStore.shared.settings.terminal.toolCalls = now == .simple ? .detailed : .simple
        case .toggleRichInput:
            if !SettingsStore.shared.settings.input.richInputEnabled {
                SettingsStore.shared.settings.input.richInputEnabled = true
            }
            setRichInput(visible: !richInputVisible)
        case .newWindow, .openSettings, .showKeybindings, .toggleHotkeyWindow, .toggleTabLayout:
            (NSApp.delegate as? AppDelegate)?.perform(action)
        }
    }

    private func setRichInput(visible: Bool) {
        richInputVisible = visible
        richInput.isHidden = !visible
        richInputCollapsed.isActive = !visible
        if visible { richInput.focusEditor() } else { activeSession?.surface.focus() }
    }

    // MARK: - Persistence

    func persist() {
        guard let file = workspaceFile else { return }
        let snap = workspace.snapshot()
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(snap) { try? data.write(to: file, options: .atomic) }
    }

    private func restoreWorkspace(from file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file),
              let snap = try? JSONDecoder().decode(WorkspaceSnapshot.self, from: data), !snap.tabs.isEmpty else { return false }
        let folders = (snap.folders ?? []).map { f -> TabFolder in
            let folder = TabFolder(name: f.name)
            folder.collapsed = f.collapsed
            return folder
        }
        var placed = Set<Int>()
        for t in snap.tabs {
            let cwd = t.cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            let tab = addTab(command: t.claude?.command, cwd: cwd, customTitle: t.customTitle, select: false, append: true)
            if let fi = t.folder, fi < folders.count {
                let folder = folders[fi]
                workspace.remove(tab)
                folder.tabs.append(tab)
                if placed.insert(fi).inserted { workspace.items.append(.folder(folder)) }
            }
        }
        let idx = min(max(0, snap.selectedIndex), workspace.tabs.count - 1)
        select(workspace.tabs[idx])
        return true
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        focusActive()
        if let tab = workspace.selectedTab { for s in tab.sessions where s.status == .attention { s.status = .idle } }
    }

    func windowWillClose(_ notification: Notification) {
        persist()
        // Windows that aren't restored on next launch would otherwise lose their chats for good.
        if workspaceFile == nil { workspace.tabs.forEach { recordClosedChat($0) } }
        statusTimer?.invalidate()
        for s in workspace.allSessions { s.surface.terminate() }
        onClose?()
    }
}

/// Hosts the tab strip / sidebar. Empty chrome drags the window (AppKit background drag); tab and folder
/// rows opt out so SwiftUI's reorder / tear-out gesture gets the drag instead.
final class ChromeHostingView: NSHostingView<ChromeView> {
    var isOverTabRow: ((NSPoint) -> Bool)?
    override var mouseDownCanMoveWindow: Bool {
        guard let window else { return true }
        return !(isOverTabRow?(window.mouseLocationOutsideOfEventStream) ?? false)
    }
}

/// The tab bar sits in the title bar band of a full-size-content window, where AppKit starts a window
/// drag on its own. That drag is started by the window server from regions registered ahead of time, so
/// locking the window at mouse-down is too late: the window is made immovable as soon as the pointer
/// *hovers* a tab row, and movable again when it leaves. Neither the title bar nor the background drag
/// can then take the gesture away from the tab.
final class BridgeWindow: NSWindow {
    var isOverTabRow: ((NSPoint) -> Bool)?
    private var hoverArea: NSTrackingArea?

    /// Starts following the pointer over the content view (works while the app is inactive too, which
    /// is the normal state of the always-on-top hotkey window).
    func installHoverTracking() {
        guard let view = contentView else { return }
        if let hoverArea { view.removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        view.addTrackingArea(area)
        hoverArea = area
        syncMovable(mouseLocationOutsideOfEventStream)
    }

    private func syncMovable(_ p: NSPoint) {
        guard NSEvent.pressedMouseButtons == 0 else { return }   // never flip mid-drag
        let over = isOverTabRow?(p) ?? false
        if isMovable == over { isMovable = !over }
    }

    override func mouseMoved(with event: NSEvent) { syncMovable(event.locationInWindow); super.mouseMoved(with: event) }
    override func mouseEntered(with event: NSEvent) { syncMovable(event.locationInWindow); super.mouseEntered(with: event) }
    override func mouseExited(with event: NSEvent) { syncMovable(event.locationInWindow); super.mouseExited(with: event) }
    override func becomeKey() { super.becomeKey(); syncMovable(mouseLocationOutsideOfEventStream) }
    override func orderFront(_ sender: Any?) { super.orderFront(sender); syncMovable(mouseLocationOutsideOfEventStream) }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            // Belt and braces for a window that appeared under a pointer that hasn't moved yet.
            if isOverTabRow?(event.locationInWindow) == true { isMovable = false }
        case .leftMouseUp:
            super.sendEvent(event)
            syncMovable(event.locationInWindow)   // the strip may have reordered under the pointer
            return
        default: break
        }
        super.sendEvent(event)
    }
}

/// NSSplitView that distributes space evenly the first time it lays out its children.
final class EvenSplitView: NSSplitView {
    private var distributed = false
    override func layout() {
        super.layout()
        guard !distributed, arrangedSubviews.count > 1, bounds.width > 0, bounds.height > 0 else { return }
        distributed = true
        let n = CGFloat(arrangedSubviews.count)
        let total = isVertical ? bounds.width : bounds.height
        let each = (total - dividerThickness * (n - 1)) / n
        for i in 0..<(arrangedSubviews.count - 1) {
            setPosition(each * CGFloat(i + 1) + dividerThickness * CGFloat(i), ofDividerAt: i)
        }
    }
}


/// Wraps a terminal with breathing room, painted in the terminal's background colour, and draws the
/// Warp-style "input block" chrome over it: a hairline + folder chip on the blank rows the shell
/// prints above its prompt, and a shortcut hint under the prompt. Hidden while a program is running.
final class PaddedSurface: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    /// Blank lines the zsh hook prints before each prompt; the chip block covers exactly these rows.
    static let promptPadRows = 3
    static let bottomInset: CGFloat = 26
    private let session: Session
    private var surface: TerminalSurface { session.surface }
    private let chipHost: NSHostingView<PromptChipView>
    private let hint = NSTextField(labelWithString: "⌘T new session     ⇧⌘A new Claude session")
    private var timer: Timer?
    private var lastGitPoll = Date.distantPast
    /// Whether the prompt block should be shown at all (shell at a prompt, path bar enabled).
    private var chromeWanted = false
    /// The simple view: the conversation with tool calls folded, drawn over everything but the rows
    /// at the bottom that Claude Code keeps for its input box.
    private var simpleHost: NSHostingView<SimpleTranscriptView>?
    private var simpleShown = false
    private var liveRows = 6
    /// The tool call Claude stopped on to ask something; the terminal shows through while it waits.
    private var askingCall: String?
    private var flowingTicks = 0

    init(session: Session) {
        self.session = session
        chipHost = NSHostingView(rootView: PromptChipView(session: session))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = surface.nativeBackgroundColor.cgColor
        surface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surface)
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            surface.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.bottomInset),
            surface.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            surface.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        chipHost.safeAreaRegions = []
        chipHost.wantsLayer = true
        chipHost.layer?.backgroundColor = surface.nativeBackgroundColor.cgColor
        chipHost.isHidden = true
        addSubview(chipHost)
        hint.font = NSFont(name: "Menlo", size: 12) ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
        hint.textColor = .quaternaryLabelColor
        hint.isHidden = true
        addSubview(hint)
        surface.onPromptRowsChanged = { [weak self] in self?.needsLayout = true }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        guard window != nil else { return }
        refreshChrome()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshChrome() }
        }
    }

    private func refreshChrome() {
        let show = SettingsStore.shared.settings.appearance.showPathBar
            && (surface.process?.running ?? false) && surface.foregroundProgram == nil
        if chromeWanted != show {
            chromeWanted = show; hint.isHidden = !show
            if show { session.refreshGit() }   // back at a prompt: whatever just ran may have switched branches
        }
        // Fallback for shells without the zsh hook: read the shell's cwd from the kernel.
        if show, let dir = surface.shellWorkingDirectory, dir != session.cwd { session.cwd = dir; session.refreshGit() }
        // Branches can change from another tab (or another app); poll gently while this prompt is on screen.
        if show, !isHiddenOrHasHiddenAncestor, window?.occlusionState.contains(.visible) == true,
           Date().timeIntervalSince(lastGitPoll) > 5 {
            lastGitPoll = Date()
            session.refreshGit()
        }
        refreshSimple()
        needsLayout = true
    }

    /// Decides whether the simple view covers the terminal right now, and how much of it.
    private func refreshSimple() {
        let wanted = SettingsStore.shared.settings.terminal.toolCalls == .simple
            && (surface.process?.running ?? false) && !isHiddenOrHasHiddenAncestor
        guard wanted, session.transcript.refresh(surface: surface), !session.transcript.entries.isEmpty else {
            askingCall = nil
            return setSimple(false)
        }
        // While a tool runs Claude Code keeps redrawing its timer. A tool call that is pending with
        // the terminal gone quiet means Claude is asking (a permission, a question): show the
        // terminal until that call is answered or output has been flowing again for a few seconds.
        let quiet = Date().timeIntervalSince(session.lastOutput)
        flowingTicks = quiet < 0.6 ? flowingTicks + 1 : 0
        let pending = session.transcript.pendingCallId
        if let asking = askingCall {
            if pending != asking || flowingTicks >= 6 { askingCall = nil }
        } else if let pending, quiet > 1.5 {
            askingCall = pending
        }
        if askingCall != nil { return setSimple(false) }
        liveRows = surface.claudeLiveRows() ?? 6
        setSimple(true)
    }

    private func setSimple(_ show: Bool) {
        if show, simpleHost == nil {
            let host = NSHostingView(rootView: SimpleTranscriptView(feed: session.transcript, onDetailed: {
                SettingsStore.shared.settings.terminal.toolCalls = .detailed
            }, onType: { [weak self] in self?.surface.focus() }))
            host.safeAreaRegions = []
            host.sizingOptions = []
            addSubview(host)
            simpleHost = host
        }
        guard simpleShown != show else { return }
        simpleShown = show
        simpleHost?.isHidden = !show
        needsLayout = true
    }

    /// Row height SwiftTerm is using. Its cell height is internal, so derive it: start from the same
    /// font formula it uses, then cross-check against the row count it gave the pty.
    private func rowMetrics() -> (rows: CGFloat, cellHeight: CGFloat) {
        let h = surface.frame.height
        let f = surface.font as CTFont
        var ch = max(1, ceil(CTFontGetAscent(f) + CTFontGetDescent(f) + CTFontGetLeading(f)))
        var rows = floor(h / ch)
        if let p = surface.process, p.running, p.childfd >= 0 {
            var ws = winsize()
            if ioctl(p.childfd, TIOCGWINSZ, &ws) == 0, ws.ws_row > 0 {
                let r = CGFloat(ws.ws_row)
                if !(ch <= h / r && ch > h / (r + 1)) {
                    let scale = window?.backingScaleFactor ?? 2
                    ch = floor((h / r) * scale) / scale
                }
                rows = r
            }
        }
        return (rows, ch)
    }

    override func layout() {
        super.layout()
        let sf = surface.frame
        let (rows, ch) = rowMetrics()
        let leftover = max(0, sf.height - rows * ch)
        // The command line starts on the last row and grows upward (zle scrolls the screen to fit a
        // multi-line or pasted line), so the block sits above however many rows it currently takes.
        let promptRows = CGFloat(max(1, surface.promptRows))
        let promptTop = sf.minY + leftover + ch * promptRows
        let fits = promptRows + CGFloat(Self.promptPadRows) <= rows
        chipHost.isHidden = !(chromeWanted && fits)
        chipHost.frame = NSRect(x: 0, y: promptTop, width: bounds.width, height: CGFloat(Self.promptPadRows) * ch)
        hint.frame = NSRect(x: 16, y: 8, width: max(0, bounds.width - 32), height: max(0, sf.minY - 12))
        if let host = simpleHost, simpleShown {
            // Too short a pane to hold both: leave it to the terminal.
            let liveTop = sf.minY + leftover + ch * CGFloat(liveRows)
            host.isHidden = bounds.height - liveTop < 80
            host.frame = NSRect(x: 0, y: liveTop, width: bounds.width, height: max(0, bounds.height - liveTop))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = surface.nativeBackgroundColor.cgColor
        chipHost.layer?.backgroundColor = surface.nativeBackgroundColor.cgColor
    }
}
