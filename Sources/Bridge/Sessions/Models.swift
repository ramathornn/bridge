import AppKit
import Observation

enum SessionStatus { case idle, working, attention, exited }

@MainActor
@Observable
final class Session: Identifiable {
    let id = UUID()
    var title = "Terminal"
    var customTitle: String?
    var cwd: String?
    var status: SessionStatus = .idle
    var lastOutput = Date.distantPast
    /// True when the most recent output arrived while this session wasn't on screen in the key window.
    var outputWhileHidden = false
    let surface: TerminalSurface
    let launchedAt = Date()
    /// Branch + working-tree state for `cwd`, nil outside a repository. Drives the branch chip.
    var git: GitSnapshot?
    @ObservationIgnored private var gitGeneration = 0
    /// The last Claude chat seen running here and the folder it ran in. Kept after Claude exits so
    /// closing the tab from a bare prompt still lands the chat in history.
    @ObservationIgnored var lastClaude: (resume: ClaudeResume, cwd: String?)?

    /// Notes the Claude chat in the foreground, if there is one with a known session id.
    func trackClaude() {
        guard let c = ClaudeResume.detect(in: surface), c.sessionId != nil else { return }
        lastClaude = (c, surface.shellWorkingDirectory ?? cwd)
    }

    var displayTitle: String {
        if let c = customTitle, !c.isEmpty { return c }
        if title.isEmpty || title == "Terminal", let cwd { return (cwd as NSString).abbreviatingWithTildeInPath }
        return title
    }

    /// What Claude has reported in this session (see `ActivityPanel`).
    @ObservationIgnored let activity = ActivityFeed()
    /// The whole conversation, tool calls included, for the simple view (see `SimpleTranscriptView`).
    @ObservationIgnored let transcript = TranscriptFeed()

    init(surface: TerminalSurface) { self.surface = surface }

    /// Re-reads git state for the current directory. Safe to call often: results from a stale
    /// call are dropped, and the view only redraws when something actually changed.
    func refreshGit() {
        guard let cwd else { if git != nil { git = nil }; return }
        gitGeneration += 1
        let generation = gitGeneration
        Task { [weak self] in
            let snapshot = await GitProbe.snapshot(cwd: cwd)
            guard let self, generation == self.gitGeneration else { return }
            if snapshot != self.git { self.git = snapshot }
        }
    }
}

/// A binary split tree. Leaves hold sessions; branches hold an orientation and two or more children.
@MainActor
final class PaneNode {
    var session: Session?
    var orientation: NSUserInterfaceLayoutOrientation = .horizontal
    var children: [PaneNode] = []
    weak var parent: PaneNode?

    init(session: Session) { self.session = session }
    init(orientation: NSUserInterfaceLayoutOrientation, children: [PaneNode]) {
        self.orientation = orientation
        self.children = children
        children.forEach { $0.parent = self }
    }

    var isLeaf: Bool { session != nil }

    var leaves: [PaneNode] {
        if let _ = session { return [self] }
        return children.flatMap { $0.leaves }
    }

    func find(_ s: Session) -> PaneNode? { leaves.first { $0.session === s } }
}

@MainActor
@Observable
final class Tab: Identifiable {
    let id = UUID()
    var customTitle: String?
    var root: PaneNode
    var activeSession: Session
    var zoomedSession: Session?

    init(session: Session) {
        root = PaneNode(session: session)
        activeSession = session
    }

    var sessions: [Session] { root.leaves.compactMap { $0.session } }

    var title: String {
        if let c = customTitle, !c.isEmpty { return c }
        return activeSession.displayTitle
    }

    var status: SessionStatus {
        if sessions.contains(where: { $0.status == .attention }) { return .attention }
        if sessions.contains(where: { $0.status == .working }) { return .working }
        if sessions.allSatisfy({ $0.status == .exited }) { return .exited }
        return .idle
    }

    /// Splits the pane holding `session`, placing `newSession` after it.
    func split(_ session: Session, with newSession: Session, orientation: NSUserInterfaceLayoutOrientation) {
        guard let leaf = root.find(session) else { return }
        let newLeaf = PaneNode(session: newSession)
        if let parent = leaf.parent, parent.orientation == orientation {
            let idx = parent.children.firstIndex { $0 === leaf } ?? parent.children.count - 1
            parent.children.insert(newLeaf, at: idx + 1)
            newLeaf.parent = parent
        } else {
            // Replace leaf with a branch [leaf, newLeaf]
            let branch = PaneNode(orientation: orientation, children: [])
            if let parent = leaf.parent, let idx = parent.children.firstIndex(where: { $0 === leaf }) {
                parent.children[idx] = branch
                branch.parent = parent
            } else {
                root = branch
            }
            branch.children = [leaf, newLeaf]
            leaf.parent = branch
            newLeaf.parent = branch
        }
        activeSession = newSession
    }

    /// Removes the pane holding `session`. Returns false when it was the last pane.
    func remove(_ session: Session) -> Bool {
        guard sessions.count > 1, let leaf = root.find(session), let parent = leaf.parent else { return false }
        parent.children.removeAll { $0 === leaf }
        if parent.children.count == 1, let only = parent.children.first {
            // Collapse the branch
            if let grand = parent.parent, let idx = grand.children.firstIndex(where: { $0 === parent }) {
                grand.children[idx] = only
                only.parent = grand
            } else {
                root = only
                only.parent = nil
            }
        }
        if zoomedSession === session { zoomedSession = nil }
        if activeSession === session { activeSession = sessions.first! }
        return true
    }
}

/// Enough to relaunch a Claude Code session that was running when Bridge quit (or was killed).
struct ClaudeResume: Codable {
    /// Claude Code session id, from `~/.claude/sessions/<pid>.json`. Nil → fall back to `--continue`.
    var sessionId: String?
    /// The flags it was launched with, minus any resume/session-id flags (e.g. `["--chrome"]`).
    var args: [String]
    /// `CLAUDE_CONFIG_DIR` the session ran with (e.g. `~/.claude-s2` behind a `claude-s2` alias). Sessions
    /// live per config dir, so resuming without it lands every tab on the default profile's latest session.
    var configDir: String?

    /// The command to type at a fresh prompt to pick the session back up.
    @MainActor var command: String {
        var parts = ["claude"]
        if let sessionId { parts += ["--resume", sessionId] } else { parts.append("--continue") }
        parts += args
        let cmd = parts.map(SuggestionEngine.shellEscape).joined(separator: " ")
        guard let configDir, !configDir.isEmpty else { return cmd }
        return "CLAUDE_CONFIG_DIR=" + SuggestionEngine.shellEscape(configDir) + " " + cmd
    }

    /// Inspects the surface's foreground process; non-nil when it's a `claude` CLI.
    @MainActor static func detect(in surface: TerminalSurface) -> ClaudeResume? {
        guard let fg = surface.foregroundProcess else { return nil }
        var argv = fg.args
        // `node /path/to/claude/cli.js …` installs: skip the interpreter.
        if argv.count > 1, (argv[0] as NSString).lastPathComponent.hasPrefix("node"), argv[1].contains("claude") {
            argv.removeFirst()
        }
        guard let exe = argv.first, (exe as NSString).lastPathComponent == "claude" else { return nil }

        var args: [String] = []
        var i = 1
        while i < argv.count {
            let a = argv[i]; i += 1
            switch a {
            case "--continue", "-c", "--fork-session": continue
            case "--resume", "-r", "--session-id":
                if i < argv.count, !argv[i].hasPrefix("-") { i += 1 }   // drop the value too
                continue
            default:
                if a.hasPrefix("--resume=") || a.hasPrefix("--session-id=") { continue }
                args.append(a)
            }
        }

        var sessionId: String?
        let configDir = ProcessArgs.environment(of: fg.pid)?["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let base = configDir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let file = base.appendingPathComponent("sessions/\(fg.pid).json")
        if let data = try? Data(contentsOf: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let id = obj["sessionId"] as? String, !id.isEmpty {
            sessionId = id
        }
        return ClaudeResume(sessionId: sessionId, args: args, configDir: configDir)
    }
}

struct WorkspaceSnapshot: Codable {
    struct TabSnapshot: Codable {
        var customTitle: String?
        var cwd: String?
        var wasClaude: Bool
        var claude: ClaudeResume?
        /// Index into `folders` when this tab lives in a folder.
        var folder: Int?
    }
    struct FolderSnapshot: Codable {
        var name: String
        var collapsed: Bool
    }
    var tabs: [TabSnapshot]
    var selectedIndex: Int
    /// Absent in files written before folders existed.
    var folders: [FolderSnapshot]?
}

/// A named group of tabs shown as one collapsible item in the tab strip.
@MainActor
@Observable
final class TabFolder: Identifiable {
    let id = UUID()
    var name: String
    var tabs: [Tab] = []
    var collapsed = false

    init(name: String) { self.name = name }

    var status: SessionStatus {
        let all = tabs.map(\.status)
        if all.contains(.attention) { return .attention }
        if all.contains(.working) { return .working }
        if !all.isEmpty, all.allSatisfy({ $0 == .exited }) { return .exited }
        return .idle
    }
}

/// One top-level entry in the tab strip: a loose tab or a folder of tabs.
enum WorkspaceItem: Identifiable {
    case tab(Tab)
    case folder(TabFolder)
    var id: UUID {
        switch self { case .tab(let t): return t.id; case .folder(let f): return f.id }
    }
}

/// One visible row/segment of the tab strip. Tabs inside a collapsed folder produce no row.
enum TabRow: Identifiable {
    case tab(Tab, TabFolder?)
    case folder(TabFolder)
    var id: UUID {
        switch self { case .tab(let t, _): return t.id; case .folder(let f): return f.id }
    }
    var folder: TabFolder? {
        switch self { case .tab(_, let f): return f; case .folder(let f): return f }
    }
}

@MainActor
@Observable
final class Workspace {
    /// Ordered strip contents. `tabs` is the flattened view of this, in display order.
    var items: [WorkspaceItem] = []
    var selectedTabID: UUID?

    /// Every tab in display order (folder members in place of their folder), ignoring collapse state.
    var tabs: [Tab] {
        items.flatMap { item -> [Tab] in
            switch item { case .tab(let t): return [t]; case .folder(let f): return f.tabs }
        }
    }

    var folders: [TabFolder] {
        items.compactMap { if case .folder(let f) = $0 { return f } else { return nil } }
    }

    /// What the strip draws, one entry per slot.
    var rows: [TabRow] {
        items.flatMap { item -> [TabRow] in
            switch item {
            case .tab(let t): return [.tab(t, nil)]
            case .folder(let f): return [.folder(f)] + (f.collapsed ? [] : f.tabs.map { .tab($0, f) })
            }
        }
    }

    var selectedTab: Tab? {
        get { tabs.first { $0.id == selectedTabID } ?? tabs.first }
        set { selectedTabID = newValue?.id }
    }

    var allSessions: [Session] { tabs.flatMap { $0.sessions } }

    func index(of tab: Tab) -> Int? { tabs.firstIndex { $0 === tab } }
    func rowIndex(of id: UUID) -> Int? { rows.firstIndex { $0.id == id } }
    func itemIndex(of id: UUID) -> Int? { items.firstIndex { $0.id == id } }
    func folder(of tab: Tab) -> TabFolder? { folders.first { f in f.tabs.contains { $0 === tab } } }

    // MARK: Mutation

    func append(_ tab: Tab) { items.append(.tab(tab)) }

    /// Inserts `tab` into `folder` at `index`, or at top level when `folder` is nil.
    func insert(_ tab: Tab, in folder: TabFolder?, at index: Int) {
        if let folder {
            folder.tabs.insert(tab, at: max(0, min(index, folder.tabs.count)))
        } else {
            items.insert(.tab(tab), at: max(0, min(index, items.count)))
        }
    }

    /// Inserts `tab` right after `anchor`, inside the same folder when `anchor` has one.
    func insert(_ tab: Tab, after anchor: Tab) {
        if let f = folder(of: anchor), let i = f.tabs.firstIndex(where: { $0 === anchor }) {
            f.tabs.insert(tab, at: i + 1)
        } else if let i = itemIndex(of: anchor.id) {
            items.insert(.tab(tab), at: i + 1)
        } else {
            append(tab)
        }
    }

    /// Takes `tab` out of the strip. Empty folders are kept unless `pruneEmpty` (drags prune on drop).
    func remove(_ tab: Tab, pruneEmpty: Bool = true) {
        if let f = folder(of: tab) {
            f.tabs.removeAll { $0 === tab }
            if pruneEmpty { pruneEmptyFolders() }
        } else {
            items.removeAll { $0.id == tab.id }
        }
    }

    func pruneEmptyFolders() {
        items.removeAll { if case .folder(let f) = $0 { return f.tabs.isEmpty } else { return false } }
    }

    /// Where a tab dropped between rows `slot-1` and `slot` should go. A folder's trailing edge counts as outside it.
    func insertionTarget(forRow slot: Int) -> (folder: TabFolder?, index: Int) {
        let rows = self.rows
        let k = max(0, min(slot, rows.count))
        let before = k > 0 ? rows[k - 1] : nil
        let after = k < rows.count ? rows[k] : nil
        if case .tab(let x, let f?) = after, before?.folder === f, let i = f.tabs.firstIndex(where: { $0 === x }) {
            return (f, i)
        }
        switch before {
        case nil: return (nil, 0)
        case .tab(let x, nil): return (nil, (itemIndex(of: x.id) ?? items.count - 1) + 1)
        case .folder(let f), .tab(_, let f?): return (nil, (itemIndex(of: f.id) ?? items.count - 1) + 1)
        }
    }

    /// Wraps `tab` in a new folder placed where the tab was (or right after its current folder).
    @discardableResult
    func wrapInFolder(_ tab: Tab, name: String) -> TabFolder {
        let folder = TabFolder(name: name)
        if let f = self.folder(of: tab) {
            remove(tab, pruneEmpty: false)
            folder.tabs = [tab]
            let i = (itemIndex(of: f.id) ?? items.count - 1) + 1
            items.insert(.folder(folder), at: i)
            pruneEmptyFolders()
        } else if let i = itemIndex(of: tab.id) {
            folder.tabs = [tab]
            items[i] = .folder(folder)
        } else {
            folder.tabs = [tab]
            items.append(.folder(folder))
        }
        return folder
    }

    /// Dissolves `folder`, leaving its tabs in place at top level.
    func ungroup(_ folder: TabFolder) {
        guard let i = itemIndex(of: folder.id) else { return }
        items.replaceSubrange(i...i, with: folder.tabs.map { .tab($0) })
    }

    func move(_ tab: Tab, to folder: TabFolder?) {
        guard self.folder(of: tab) !== folder else { return }
        let origin = self.folder(of: tab)
        remove(tab, pruneEmpty: false)
        if let folder { folder.tabs.append(tab) }
        else if let origin, let i = itemIndex(of: origin.id) { items.insert(.tab(tab), at: i + 1) }
        else { append(tab) }
        pruneEmptyFolders()
    }

    func uniqueFolderName() -> String {
        let taken = Set(folders.map(\.name))
        if !taken.contains("Folder") { return "Folder" }
        var n = 2
        while taken.contains("Folder \(n)") { n += 1 }
        return "Folder \(n)"
    }

    // MARK: Drag reordering (one row hop at a time, so folders are entered and left predictably)

    /// Moves `tab` toward row `want`. Does not prune emptied folders; call `pruneEmptyFolders()` when the drag ends.
    func move(_ tab: Tab, toRow want: Int) {
        var steps = 0
        while let from = rowIndex(of: tab.id), from != want, steps < 64 {
            steps += 1
            let rows = self.rows
            if want > from {
                guard from + 1 < rows.count else { break }
                hopForward(tab, over: rows[from + 1])
            } else {
                guard from > 0 else { break }
                hopBackward(tab, over: rows[from - 1])
            }
        }
    }

    private func hopForward(_ tab: Tab, over row: TabRow) {
        let mine = folder(of: tab)
        switch row {
        case .tab(let x, nil):
            remove(tab, pruneEmpty: false)
            insert(tab, in: nil, at: (itemIndex(of: x.id) ?? items.count - 1) + 1)
        case .folder(let f):
            remove(tab, pruneEmpty: false)
            if f.collapsed { insert(tab, in: nil, at: (itemIndex(of: f.id) ?? items.count - 1) + 1) }
            else { insert(tab, in: f, at: 0) }
        case .tab(let x, let f?):
            if mine === f, f.tabs.last === x {
                // Leaving through the folder's far edge.
                remove(tab, pruneEmpty: false)
                insert(tab, in: nil, at: (itemIndex(of: f.id) ?? items.count - 1) + 1)
            } else {
                remove(tab, pruneEmpty: false)
                insert(tab, in: f, at: (f.tabs.firstIndex { $0 === x } ?? f.tabs.count - 1) + 1)
            }
        }
    }

    private func hopBackward(_ tab: Tab, over row: TabRow) {
        let mine = folder(of: tab)
        switch row {
        case .tab(let x, nil):
            remove(tab, pruneEmpty: false)
            insert(tab, in: nil, at: itemIndex(of: x.id) ?? 0)
        case .folder(let f):
            remove(tab, pruneEmpty: false)
            insert(tab, in: nil, at: itemIndex(of: f.id) ?? 0)
        case .tab(let x, let f?):
            remove(tab, pruneEmpty: false)
            let xi = f.tabs.firstIndex { $0 === x } ?? 0
            // From outside, stepping onto the folder's last tab joins it at the end.
            insert(tab, in: f, at: mine === f ? xi : xi + 1)
        }
    }

    /// Moves a whole folder toward row `want`, hopping over neighbouring items only once the cursor has fully cleared them.
    func move(_ folder: TabFolder, toRow want: Int) {
        var steps = 0
        while let from = rowIndex(of: folder.id), from != want, steps < 64, let i = itemIndex(of: folder.id) {
            steps += 1
            if want > from {
                guard i + 1 < items.count else { break }
                let other = rowCount(of: items[i + 1])
                guard want >= from + other else { break }
                items.swapAt(i, i + 1)
            } else {
                guard i > 0 else { break }
                let other = rowCount(of: items[i - 1])
                guard want <= from - other else { break }
                items.swapAt(i, i - 1)
            }
        }
    }

    private func rowCount(of item: WorkspaceItem) -> Int {
        switch item {
        case .tab: return 1
        case .folder(let f): return f.collapsed ? 1 : 1 + f.tabs.count
        }
    }

    // MARK: Persistence

    func snapshot() -> WorkspaceSnapshot {
        let idx = selectedTab.flatMap { index(of: $0) } ?? 0
        let folders = self.folders
        return WorkspaceSnapshot(tabs: tabs.map { t in
            let s = t.activeSession
            // Prefer the active pane; otherwise any pane in the tab that's running claude.
            let ordered = [s] + t.sessions.filter { $0 !== s }
            let claude = ordered.lazy.compactMap { ClaudeResume.detect(in: $0.surface) }.first
            let folder = self.folder(of: t).flatMap { f in folders.firstIndex { $0 === f } }
            return .init(customTitle: t.customTitle, cwd: s.surface.shellWorkingDirectory ?? s.cwd,
                         wasClaude: claude != nil || s.title.contains("Claude") || s.title.contains("✳"),
                         claude: claude, folder: folder)
        }, selectedIndex: idx, folders: folders.map { .init(name: $0.name, collapsed: $0.collapsed) })
    }
}
