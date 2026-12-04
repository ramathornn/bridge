import SwiftUI

struct ChromeActions {
    var select: (Tab) -> Void
    var close: (Tab) -> Void
    var newTab: () -> Void
    var newClaude: () -> Void
    var rename: (Tab) -> Void
    /// Commits an inline rename (nil restores the automatic title).
    var setTitle: (Tab, String?) -> Void
    /// Moves a tab toward a strip row (see `Workspace.move(_:toRow:)`).
    var move: (Tab, Int) -> Void
    var newFolder: (Tab) -> Void
    var moveToFolder: (Tab, TabFolder?) -> Void
    var toggleFolder: (TabFolder) -> Void
    var renameFolder: (TabFolder) -> Void
    var setFolderName: (TabFolder, String) -> Void
    var ungroup: (TabFolder) -> Void
    var closeFolder: (TabFolder) -> Void
    var newTabInFolder: (TabFolder) -> Void
    var moveFolder: (TabFolder, Int) -> Void
    var folderDragEnded: (TabFolder) -> Void
    var togglePin: () -> Void
    var toggleLayout: () -> Void
    var toggleActivity: () -> Void
    var toggleHistory: () -> Void
    var openSettings: () -> Void
    /// Called while a tab is being dragged / when it is dropped, with the cursor in screen coordinates.
    var dragMoved: (Tab, NSPoint) -> Void
    var dragEnded: (Tab, NSPoint) -> Void
}

/// Whether ⌘ is currently held; Warp shows the ⌘n tab hints only then.
@MainActor
@Observable
final class KeyState {
    static let shared = KeyState()
    var commandHeld = false
}

/// Live state for a tab or folder row being dragged within a tab strip.
@MainActor
@Observable
final class TabDragState {
    var id: UUID?
    var anchor = 0
    var translation: CGSize = .zero
    func reset() { id = nil; translation = .zero }
}

/// One drag gesture that reorders strip rows live along `axis`. Tabs are also selected and report
/// cursor position (screen coords) so the window can tear them out or dock them elsewhere.
private struct RowDragModifier: ViewModifier {
    var row: TabRow
    var index: Int
    var slot: CGFloat
    var axis: Axis
    var drag: TabDragState
    var workspace: Workspace
    var actions: ChromeActions

    func body(content: Content) -> some View {
        let active = drag.id == row.id
        let shift = CGFloat(index - drag.anchor) * slot
        content
            .offset(x: active && axis == .horizontal ? drag.translation.width - shift : 0,
                    y: active && axis == .vertical ? drag.translation.height - shift : 0)
            .zIndex(active ? 1 : 0)
            // High priority so the row's tap / double-tap gestures can't swallow the drag; they still
            // fire when the mouse goes up without moving, because the drag fails below 4pt.
            .highPriorityGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { v in
                        if drag.id != row.id {
                            drag.id = row.id
                            drag.anchor = index
                            if case .tab(let tab, _) = row { actions.select(tab) }
                        }
                        drag.translation = v.translation
                        let delta = axis == .horizontal ? v.translation.width : v.translation.height
                        let want = max(0, min(workspace.rows.count - 1, drag.anchor + Int((delta / slot).rounded())))
                        if let from = workspace.rowIndex(of: row.id), want != from {
                            switch row {
                            case .tab(let tab, _): actions.move(tab, want)
                            case .folder(let folder): actions.moveFolder(folder, want)
                            }
                        }
                        if case .tab(let tab, _) = row { actions.dragMoved(tab, NSEvent.mouseLocation) }
                    }
                    .onEnded { _ in
                        drag.reset()
                        switch row {
                        case .tab(let tab, _): actions.dragEnded(tab, NSEvent.mouseLocation)
                        case .folder(let folder): actions.folderDragEnded(folder)
                        }
                    }
            )
    }
}

/// Context menu shared by both tab layouts.
private struct TabMenu: View {
    var tab: Tab
    var workspace: Workspace
    var actions: ChromeActions
    var body: some View {
        let current = workspace.folder(of: tab)
        Button("Rename") { actions.rename(tab) }
        Button("Close Tab") { actions.close(tab) }
        Divider()
        Button("New Folder with This Tab") { actions.newFolder(tab) }
        if !workspace.folders.isEmpty {
            Menu("Move to Folder") {
                ForEach(workspace.folders) { f in
                    Button(f.name) { actions.moveToFolder(tab, f) }.disabled(f === current)
                }
                if current != nil {
                    Divider()
                    Button("Remove from Folder") { actions.moveToFolder(tab, nil) }
                }
            }
        }
        Divider()
        Button("New Claude Session") { actions.newClaude() }
    }
}

/// Context menu for a folder header in either layout.
private struct FolderMenu: View {
    var folder: TabFolder
    var actions: ChromeActions
    var body: some View {
        Button("Rename Folder") { actions.renameFolder(folder) }
        Button("New Tab in Folder") { actions.newTabInFolder(folder) }
        Button(folder.collapsed ? "Expand" : "Collapse") { actions.toggleFolder(folder) }
        Divider()
        Button("Ungroup") { actions.ungroup(folder) }
        Button("Close Folder") { actions.closeFolder(folder) }
    }
}

/// Count pill + status shown on a collapsed folder so hidden tabs still signal.
private struct FolderBadge: View {
    var folder: TabFolder
    var body: some View {
        HStack(spacing: 4) {
            Text("\(folder.tabs.count)").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(Chrome.hover))
            if folder.status != .idle { StatusDot(status: folder.status) }
        }
    }
}

struct ChromeView: View {
    var workspace: Workspace
    var state: WindowChromeState
    var actions: ChromeActions

    var body: some View {
        Group {
            if state.layout == .top {
                TopTabBar(workspace: workspace, state: state, actions: actions)
            } else {
                SideTabList(workspace: workspace, state: state, actions: actions)
            }
        }
        .background(state.isHotkeyWindow ? Color.accentColor.opacity(0.08) : .clear)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Badge that marks the dedicated hotkey window so it can't be mistaken for a normal one.
struct HotkeyBadge: View {
    var body: some View {
        Image(systemName: "bolt.fill").font(.system(size: 10, weight: .bold))
        .foregroundStyle(Color.accentColor)
        .frame(width: 22, height: 22)
        .background(Circle().fill(Color.accentColor.opacity(0.14)))
        .help("Dedicated hotkey window. ⇧⌘T shows and hides it from anywhere.")
    }
}

private enum Chrome {
    static let trafficLights: CGFloat = 70
    static let leftControls: CGFloat = 64
    static let rightControls: CGFloat = 152
    static let plusWidth: CGFloat = 30
    static let barHeight: CGFloat = 34
    static let active = Color.primary.opacity(0.075)
    static let hover = Color.primary.opacity(0.035)
    static let line = Color.primary.opacity(0.1)
    static let sideRowHeight: CGFloat = 40
    static let sideRowSpacing: CGFloat = 1
    static var tabsLeading: CGFloat { trafficLights + leftControls }
    /// Width the top bar leaves for the tab strip in a window `width` wide.
    static func topAvailable(width: CGFloat) -> CGFloat { max(0, width - tabsLeading - 1 - plusWidth - rightControls) }
    /// Tab width used by the top bar for `count` tabs in a window `width` wide: 200 at rest, squeezing
    /// to 140 as tabs are added; past that the strip scrolls sideways instead of shrinking further.
    static func topTabWidth(count: Int, width: CGFloat) -> CGFloat {
        min(200, max(140, topAvailable(width: width) / CGFloat(max(1, count)) - 1))
    }
    /// Horizontal distance between the leading edges of two adjacent top tabs (tab + 1pt separator).
    static func topSlot(count: Int, width: CGFloat) -> CGFloat { topTabWidth(count: count, width: width) + 1 }
    static var sideSlot: CGFloat { sideRowHeight + sideRowSpacing }
}

private struct ControlButtons: View {
    var state: WindowChromeState
    var actions: ChromeActions
    var body: some View {
        HStack(spacing: 2) {
            IconButton(systemName: state.layout == .top ? "sidebar.left" : "rectangle.topthird.inset.filled",
                       help: "Tabs top / left  ⇧⌘B", action: actions.toggleLayout)
            IconButton(systemName: "clock.arrow.circlepath", tint: state.historyOpen ? .accentColor : nil,
                       help: "History: closed Claude chats", action: actions.toggleHistory)
            IconButton(systemName: "list.bullet.rectangle.portrait", tint: state.activityOpen ? .accentColor : nil,
                       help: "Activity: what Claude reported in this tab  ⇧⌘I", action: actions.toggleActivity)
            IconButton(systemName: state.pinned ? "pin.fill" : "pin", tint: state.pinned ? .accentColor : nil,
                       help: "Keep on top of other windows  ⇧⌘P", action: actions.togglePin)
            RemoteButton()
            IconButton(systemName: "gearshape", help: "Settings  ⌘,", action: actions.openSettings)
        }
    }
}

private struct IconButton: View {
    var systemName: String
    var tint: Color? = nil
    var help: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint ?? .secondary)
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(hover ? Chrome.hover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

struct StatusDot: View {
    var status: SessionStatus
    @State private var pulse = false
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .opacity(status == .working ? (pulse ? 0.3 : 1) : 1)
            .animation(status == .working ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
    }
    private var color: Color {
        switch status {
        case .working: return .blue
        case .attention: return .orange
        case .exited: return .gray
        case .idle: return .clear
        }
    }
}

// MARK: - Top layout

struct TopTabBar: View {
    var workspace: Workspace
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var drag = TabDragState()

    var body: some View {
        GeometryReader { geo in
            let rows = workspace.rows
            let count = rows.count
            let tabWidth = Chrome.topTabWidth(count: count, width: geo.size.width)
            HStack(spacing: 0) {
                Color.clear.frame(width: Chrome.trafficLights)
                HStack(spacing: 2) {
                    IconButton(systemName: "sidebar.left", help: "Tabs top / left  ⇧⌘B", action: actions.toggleLayout)
                    IconButton(systemName: "clock.arrow.circlepath", tint: state.historyOpen ? .accentColor : nil,
                               help: "History: closed Claude chats", action: actions.toggleHistory)
                }
                .frame(width: Chrome.leftControls)
                Rectangle().fill(Chrome.line).frame(width: 1)
                ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                        HStack(spacing: 0) {
                            switch row {
                            case .tab(let tab, let folder):
                                TabSegment(tab: tab, index: workspace.index(of: tab) ?? idx, selected: workspace.selectedTab === tab,
                                           inFolder: folder != nil, width: tabWidth, workspace: workspace, state: state, actions: actions)
                            case .folder(let folder):
                                FolderSegment(folder: folder, width: tabWidth, state: state, actions: actions)
                            }
                            Rectangle().fill(Chrome.line).frame(width: 1)
                        }
                        .modifier(RowDragModifier(row: row, index: idx, slot: Chrome.topSlot(count: count, width: geo.size.width),
                                                  axis: .horizontal, drag: drag, workspace: workspace, actions: actions))
                        .id(row.id)
                    }
                }
                }
                // Hug the tabs until they fill the bar; beyond that the strip scrolls and "+" stays put.
                .frame(width: min(CGFloat(count) * (tabWidth + 1), Chrome.topAvailable(width: geo.size.width)))
                .onChange(of: workspace.selectedTab?.id) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                }
                .onChange(of: count) { _, _ in
                    if let id = workspace.selectedTab?.id { proxy.scrollTo(id) }
                }
                }
                IconButton(systemName: "plus", help: "New tab  ⌘T", action: actions.newTab)
                    .frame(width: Chrome.plusWidth)
                    .contextMenu { Button("New Claude Session  ⇧⌘A", action: actions.newClaude) }
                Spacer(minLength: 0)
                if state.isHotkeyWindow { HotkeyBadge().padding(.trailing, 8) }
                HStack(spacing: 2) {
                    IconButton(systemName: "list.bullet.rectangle.portrait", tint: state.activityOpen ? .accentColor : nil,
                               help: "Activity: what Claude reported in this tab  ⇧⌘I", action: actions.toggleActivity)
                    IconButton(systemName: state.pinned ? "pin.fill" : "pin", tint: state.pinned ? .accentColor : nil,
                               help: "Keep on top of other windows  ⇧⌘P", action: actions.togglePin)
                    RemoteButton()
                    IconButton(systemName: "gearshape", help: "Settings  ⌘,", action: actions.openSettings)
                }
                .padding(.trailing, 10)
            }
            .frame(height: Chrome.barHeight)
        }
        .frame(height: Chrome.barHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(Chrome.line).frame(height: 1) }
    }
}

/// Text field shown in place of a tab or folder title while renaming. Return saves, Esc cancels, losing focus saves.
/// `commit` receives nil when the field was cleared.
struct InlineTitleField: View {
    var initial: String
    var commit: (String?) -> Void
    var cancel: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    init(tab: Tab, actions: ChromeActions) {
        self.init(initial: tab.customTitle ?? tab.title,
                  commit: { actions.setTitle(tab, $0) },
                  cancel: { actions.setTitle(tab, tab.customTitle) })
    }

    init(folder: TabFolder, actions: ChromeActions) {
        self.init(initial: folder.name,
                  commit: { actions.setFolderName(folder, $0 ?? folder.name) },
                  cancel: { actions.setFolderName(folder, folder.name) })
    }

    init(initial: String, commit: @escaping (String?) -> Void, cancel: @escaping () -> Void) {
        self.initial = initial; self.commit = commit; self.cancel = cancel
    }

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .focused($focused)
            .onAppear { text = initial; focused = true }
            .onSubmit { save() }
            .onExitCommand { cancel() }
            .onChange(of: focused) { _, now in if !now { save() } }
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespaces)
        commit(t.isEmpty ? nil : t)
    }
}

/// Folder header in the top strip. Click toggles, double-click renames.
private struct FolderSegment: View {
    var folder: TabFolder
    var width: CGFloat
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var hovering = false

    var body: some View {
        let editing = state.editingTabID == folder.id
        HStack(spacing: 5) {
            Image(systemName: folder.collapsed ? "chevron.right" : "chevron.down")
                .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary).frame(width: 8)
            Image(systemName: "folder.fill").font(.system(size: 10)).foregroundStyle(Color.accentColor)
            if editing {
                InlineTitleField(folder: folder, actions: actions)
            } else {
                Text(folder.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                if folder.collapsed { FolderBadge(folder: folder) }
            }
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: Chrome.barHeight)
        .background(Color.accentColor.opacity(hovering ? 0.16 : 0.1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if !editing { actions.renameFolder(folder) } }
        .onTapGesture { if !editing { actions.toggleFolder(folder) } }
        .contextMenu { FolderMenu(folder: folder, actions: actions) }
        .help(folder.collapsed ? "Expand folder" : "Collapse folder")
    }
}

private struct TabSegment: View {
    var tab: Tab
    var index: Int
    var selected: Bool
    var inFolder: Bool
    var width: CGFloat
    var workspace: Workspace
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var hovering = false

    var body: some View {
        let editing = state.editingTabID == tab.id
        HStack(spacing: 6) {
            if tab.status != .idle { StatusDot(status: tab.status) }
            if editing {
                InlineTitleField(tab: tab, actions: actions)
            } else {
                Text(tab.title)
                    .font(.system(size: 11, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if index < 9, KeyState.shared.commandHeld {
                    Text("⌘\(index + 1)").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: Chrome.barHeight)
        .background(inFolder ? Color.accentColor.opacity(0.04) : .clear)
        .background(selected ? Chrome.active : (hovering ? Chrome.hover : .clear))
        .overlay(alignment: .bottom) {
            if inFolder { Rectangle().fill(Color.accentColor.opacity(0.55)).frame(height: 2) }
        }
        .overlay(alignment: .trailing) {
            if hovering && !editing {
                Button(action: { actions.close(tab) }) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        .frame(width: 16, height: 16)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .windowBackgroundColor)))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Close  ⌘W")
                .padding(.trailing, 5)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if !editing { actions.rename(tab) } }
        .onTapGesture { if !editing { actions.select(tab) } }
        .contextMenu { TabMenu(tab: tab, workspace: workspace, actions: actions) }
    }
}

// MARK: - Left layout

struct SideTabList: View {
    var workspace: Workspace
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var drag = TabDragState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Color.clear.frame(width: Chrome.trafficLights, height: 1)
                Spacer()
                IconButton(systemName: "plus", help: "New tab  ⌘T", action: actions.newTab)
                    .contextMenu { Button("New Claude Session  ⇧⌘A", action: actions.newClaude) }
                    .padding(.trailing, 6)
            }
            .frame(height: Chrome.barHeight)
            HStack {
                Text("SESSIONS").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                if state.isHotkeyWindow { HotkeyBadge() }
            }
            .padding(.horizontal, 14).padding(.bottom, 4)
            ScrollView {
                LazyVStack(spacing: Chrome.sideRowSpacing) {
                    ForEach(Array(workspace.rows.enumerated()), id: \.element.id) { idx, row in
                        Group {
                            switch row {
                            case .tab(let tab, let folder):
                                SideTabRow(tab: tab, index: workspace.index(of: tab) ?? idx, selected: workspace.selectedTab === tab,
                                           inFolder: folder != nil, workspace: workspace, state: state, actions: actions)
                            case .folder(let folder):
                                SideFolderRow(folder: folder, state: state, actions: actions)
                            }
                        }
                        .modifier(RowDragModifier(row: row, index: idx, slot: Chrome.sideSlot,
                                                  axis: .vertical, drag: drag, workspace: workspace, actions: actions))
                    }
                }
                .padding(.horizontal, 8)
            }
            Spacer(minLength: 0)
            Divider().padding(.horizontal, 8)
            VStack(spacing: 0) {
                SidebarAction(title: "New session", systemName: "plus", hint: "⌘T", action: actions.newTab)
                SidebarAction(title: "New Claude session", systemName: "sparkle", hint: "⇧⌘A", action: actions.newClaude)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            HStack {
                ControlButtons(state: state, actions: actions)
                Spacer()
                Text(BridgeBrand.vendor).font(.system(size: 9)).foregroundStyle(.quaternary)
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .overlay(alignment: .trailing) { Rectangle().fill(Chrome.line).frame(width: 1) }
    }
}

private struct SidebarAction: View {
    var title: String
    var systemName: String
    var hint: String
    var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemName).font(.system(size: 11, weight: .medium)).frame(width: 14)
                Text(title).font(.system(size: 12))
                Spacer()
                Text(hint).font(.system(size: 10)).foregroundStyle(.quaternary)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 5).fill(hover ? Chrome.hover : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Folder header in the sidebar. Click toggles, double-click renames.
private struct SideFolderRow: View {
    var folder: TabFolder
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var hovering = false

    var body: some View {
        let editing = state.editingTabID == folder.id
        HStack(spacing: 8) {
            Image(systemName: folder.collapsed ? "chevron.right" : "chevron.down")
                .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary).frame(width: 8)
            Image(systemName: "folder.fill").font(.system(size: 11)).foregroundStyle(Color.accentColor)
            if editing {
                InlineTitleField(folder: folder, actions: actions)
            } else {
                Text(folder.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            }
            Spacer(minLength: 2)
            if folder.collapsed { FolderBadge(folder: folder) }
        }
        .padding(.horizontal, 8).frame(height: Chrome.sideRowHeight)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.accentColor.opacity(hovering ? 0.16 : 0.1)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if !editing { actions.renameFolder(folder) } }
        .onTapGesture { if !editing { actions.toggleFolder(folder) } }
        .contextMenu { FolderMenu(folder: folder, actions: actions) }
    }
}

private struct SideTabRow: View {
    var tab: Tab
    var index: Int
    var selected: Bool
    var inFolder: Bool
    var workspace: Workspace
    var state: WindowChromeState
    var actions: ChromeActions
    @State private var hovering = false

    var body: some View {
        let editing = state.editingTabID == tab.id
        HStack(spacing: 8) {
            if inFolder { Rectangle().fill(Color.accentColor.opacity(0.45)).frame(width: 2, height: 22) }
            ZStack { StatusDot(status: tab.status) }.frame(width: 8)
            VStack(alignment: .leading, spacing: 1) {
                if editing {
                    InlineTitleField(tab: tab, actions: actions)
                } else {
                    Text(tab.title).font(.system(size: 11, weight: selected ? .semibold : .regular)).lineLimit(1)
                }
                if let cwd = tab.activeSession.cwd {
                    Text((cwd as NSString).abbreviatingWithTildeInPath).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 2)
            if hovering && !editing {
                Button(action: { actions.close(tab) }) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Chrome.hover))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
            } else if index < 9, KeyState.shared.commandHeld {
                Text("⌘\(index + 1)").font(.system(size: 9)).foregroundStyle(.quaternary)
            }
        }
        .padding(.leading, inFolder ? 14 : 8).padding(.trailing, 8).frame(height: Chrome.sideRowHeight)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(selected ? Chrome.active : (hovering ? Chrome.hover : .clear)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(selected ? Chrome.line : .clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if !editing { actions.rename(tab) } }
        .onTapGesture { if !editing { actions.select(tab) } }
        .contextMenu { TabMenu(tab: tab, workspace: workspace, actions: actions) }
    }
}

/// A small floating label that follows the cursor while a tab is dragged outside its window.
@MainActor
final class TabDragGhost {
    static let shared = TabDragGhost()
    private var panel: NSPanel?
    private var label = NSTextField(labelWithString: "")

    func show(title: String, at p: NSPoint) {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 160, height: 30),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.level = .popUpMenu
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let box = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
            box.wantsLayer = true
            box.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            box.layer?.cornerRadius = 6
            box.layer?.borderWidth = 1
            box.layer?.borderColor = NSColor.separatorColor.cgColor
            box.autoresizingMask = [.width, .height]
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.alignment = .center
            label.lineBreakMode = .byTruncatingMiddle
            label.frame = box.bounds.insetBy(dx: 10, dy: 7)
            label.autoresizingMask = [.width, .height]
            box.addSubview(label)
            panel.contentView = box
            self.panel = panel
        }
        label.stringValue = title
        move(to: p)
        panel?.orderFrontRegardless()
    }

    func move(to p: NSPoint) {
        guard let panel else { return }
        panel.setFrameOrigin(NSPoint(x: p.x - 40, y: p.y - 15))
    }

    func hide() { panel?.orderOut(nil) }
}

/// Geometry shared with the window controller for computing drop positions.
enum TabStripMetrics {
    static var barHeight: CGFloat { Chrome.barHeight }
    static var tabsLeading: CGFloat { Chrome.tabsLeading + 1 }
    static func topSlot(count: Int, width: CGFloat) -> CGFloat { Chrome.topSlot(count: count, width: width) }
    static func topStripWidth(width: CGFloat) -> CGFloat { Chrome.topAvailable(width: width) }
    static var sideSlot: CGFloat { Chrome.sideSlot }
}

/// Hairline + folder / branch / changes chips drawn over the blank rows above the shell prompt (Warp-style).
struct PromptChipView: View {
    /// Gap between the terminal's last row and the divider above the chips.
    static let topPadding: CGFloat = 10
    var session: Session
    @State private var showBranches = false

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: Self.topPadding)   // breathing room under the last output line
            Rectangle().fill(Chrome.line).frame(height: 1)
            HStack(spacing: 6) {
                PromptChip(icon: "folder", text: session.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "~")
                    .help("Change working directory")
                    .onTapGesture { chooseDirectory() }
                if let git = session.git {
                    PromptChip(icon: git.detached ? "smallcircle.filled.circle" : "arrow.triangle.branch", text: git.head, tint: .green)
                        .help(git.detached ? "Detached HEAD. Click to switch branch or tag" : "Switch branch or tag")
                        .onTapGesture { showBranches = true }
                        .popover(isPresented: $showBranches, arrowEdge: .top) {
                            BranchPicker(root: git.root, current: git.detached ? nil : git.head) { ref in
                                showBranches = false
                                checkout(ref)
                            }
                        }
                    if git.isDirty {
                        PromptChip(icon: "doc") {
                            HStack(spacing: 4) {
                                Text("\(git.changedFiles)")
                                if git.insertions > 0 || git.deletions > 0 {
                                    Text("•").foregroundStyle(.tertiary)
                                    if git.insertions > 0 { Text("+\(git.insertions)").foregroundStyle(.green) }
                                    if git.deletions > 0 { Text("−\(git.deletions)").foregroundStyle(.red) }
                                }
                            }
                        }
                        .help("\(git.changedFiles) changed file\(git.changedFiles == 1 ? "" : "s"). Click to run git status")
                        .onTapGesture { run("git status") }
                    }
                }
                Spacer()
            }
            .padding(.leading, 16)
            .frame(maxHeight: .infinity)
        }
    }

    /// Warp-style: clicking the chip picks a folder and `cd`s the shell there.
    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Go"
        if let cwd = session.cwd { panel.directoryURL = URL(fileURLWithPath: cwd) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("cd " + SuggestionEngine.shellEscape(url.path))
    }

    /// Switches via the shell itself so the command shows in the transcript and any error is visible.
    private func checkout(_ ref: GitRef) {
        run("git checkout " + SuggestionEngine.shellEscape(ref.name))
    }

    private func run(_ command: String) {
        session.surface.insertText(command)
        session.surface.submit()
        session.surface.focus()
    }
}

/// One bordered pill in the prompt block. Content defaults to `text`.
private struct PromptChip<Content: View>: View {
    var icon: String
    var tint: Color = .primary
    @ViewBuilder var content: Content
    @State private var hovering = false

    init(icon: String, tint: Color = .primary, @ViewBuilder content: () -> Content) {
        self.icon = icon; self.tint = tint; self.content = content()
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
            content.font(.custom("Menlo-Bold", size: 13)).lineLimit(1).truncationMode(.head)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 4).fill(hovering ? Chrome.hover : Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Chrome.line, lineWidth: 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

extension PromptChip where Content == Text {
    init(icon: String, text: String, tint: Color = .primary) {
        self.init(icon: icon, tint: tint) { Text(text) }
    }
}

/// Searchable list of local branches, remote branches and tags (Warp-style). Return picks the top match.
struct BranchPicker: View {
    var root: String
    /// Current branch name, nil when detached.
    var current: String?
    var pick: (GitRef) -> Void
    @State private var query = ""
    @State private var refs = GitRefs()
    @State private var loaded = false
    @FocusState private var searchFocused: Bool

    private var sections: [(title: String, refs: [GitRef])] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        func filter(_ list: [GitRef]) -> [GitRef] { q.isEmpty ? list : list.filter { $0.display.lowercased().contains(q) } }
        return [("Branches", filter(refs.local)), ("Remote", filter(refs.remote)), ("Tags", filter(refs.tags))]
            .filter { !$0.1.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                TextField("Search branches and tags…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFocused)
                    .onSubmit { if let first = sections.first?.refs.first { pick(first) } }
            }
            .padding(.horizontal, 10).frame(height: 32)
            Divider()
            if !loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sections.isEmpty {
                Text(refs.isEmpty ? "No branches or tags" : "No matches")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1, pinnedViews: .sectionHeaders) {
                        ForEach(sections, id: \.title) { section in
                            Section {
                                ForEach(section.refs) { ref in
                                    BranchRow(ref: ref, isCurrent: ref.kind == .local && ref.name == current) { pick(ref) }
                                }
                            } header: {
                                Text(section.title.uppercased())
                                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                                    .padding(.horizontal, 12).padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(nsColor: .windowBackgroundColor))
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 320, height: 340)
        .task {
            refs = await GitProbe.refs(root: root)
            loaded = true
            searchFocused = true
        }
    }
}

private struct BranchRow: View {
    var ref: GitRef
    var isCurrent: Bool
    var action: () -> Void
    @State private var hovering = false

    private var icon: String {
        switch ref.kind {
        case .local: return "arrow.triangle.branch"
        case .remote: return "cloud"
        case .tag: return "tag"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 14)
                Text(ref.display).font(.system(size: 12, weight: isCurrent ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if isCurrent { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.accentColor) }
            }
            .padding(.horizontal, 12).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Chrome.active : .clear).padding(.horizontal, 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Opens the phone-remote switch. Tinted while the remote page is being served.
private struct RemoteButton: View {
    var server = RemoteServer.shared
    @State private var open = false
    var body: some View {
        IconButton(systemName: "antenna.radiowaves.left.and.right", tint: server.isOn ? .accentColor : nil,
                   help: "Remote: your tabs on your phone, local network only") { open.toggle() }
            .popover(isPresented: $open, arrowEdge: .bottom) { RemotePanel() }
    }
}
