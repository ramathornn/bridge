import AppKit
import Darwin
import SwiftTerm

@MainActor
protocol TerminalSurfaceDelegate: AnyObject {
    func surfaceTitleChanged(_ surface: TerminalSurface, title: String)
    func surfaceDirectoryChanged(_ surface: TerminalSurface, path: String?)
    func surfaceProcessExited(_ surface: TerminalSurface, code: Int32?)
    func surfaceDidOutput(_ surface: TerminalSurface)
}

/// The terminal engine. Today this is SwiftTerm; the rest of Bridge only talks to this class,
/// so libghostty (or anything else) can be swapped in later without touching the app shell.
@MainActor
final class TerminalSurface: LocalProcessTerminalView {
    /// The window is draggable by its background (chrome). Never let a drag that starts on terminal text
    /// move the window — it should select text instead.
    override var mouseDownCanMoveWindow: Bool { false }

    weak var surfaceDelegate: TerminalSurfaceDelegate?
    private(set) var currentDirectory: String?
    private var copyOnSelect = true
    private var pendingInput: String?
    private var bridge: SurfaceBridge?
    var onFocus: (() -> Void)?
    private var autocompleteEnabled = true
    private let ghost = GhostText()
    private var line = CommandLine(buffer: "", cursor: 0)

    init(settings: BridgeSettings) {
        var options = TerminalOptions.default
        options.scrollback = settings.general.scrollbackLines
        options.cursorStyle = Self.cursorStyle(settings.appearance)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600), font: Self.font(settings.appearance), options: options)
        let bridge = SurfaceBridge(owner: self)
        self.bridge = bridge
        processDelegate = bridge
        applyAppearance(settings)
        scrollerStyle = .legacy   // reserves the strip on the right; Bridge draws its own scrollbar there (see Scrollbar)
        scrollbarLimit = settings.general.scrollbackLines
        installScrollbar()
        nonisolated(unsafe) weak var weakSelf = self
        setProcessOutputHandler {
            Task { @MainActor in weakSelf?.noteOutput() }
        }
        addSubview(ghost)
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        installKeyMonitor()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Lifecycle

    func launch(shell: String, cwd: String?, thenType command: String? = nil, promptPadding: Int = 0, hidePrompt: Bool = false) {
        var env = ProcessInfo.processInfo.environment
        // Never leak the launcher's Claude Code session into the shells we spawn (otherwise Claude Code
        // inside Bridge thinks it's a child session and disables transcript saving).
        for key in env.keys where key == "CLAUDECODE" || key.hasPrefix("CLAUDE_") { env[key] = nil }
        env.merge(ShellIntegration.environment(shell: shell, padLines: promptPadding, hidePrompt: hidePrompt, base: env)) { _, new in new }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = BridgeBrand.appName
        env["TERM_PROGRAM_VERSION"] = BridgeBrand.version
        env["HELM_SESSION"] = "1"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        let envArray = env.map { "\($0.key)=\($0.value)" }
        let name = (shell as NSString).lastPathComponent
        pendingInput = command.map { $0 + "\r" }
        let start: () -> Void = { [weak self] in
            guard let self else { return }
            self.startProcess(executable: shell, args: [], environment: envArray, execName: "-" + name, currentDirectory: cwd)
        }
        // Wait until the view has a real size so the pty rows are right before the shell prints its prompt.
        if hasRealSize { begin(start) } else { pendingLaunch = start }
    }

    /// Set from settings; when true the first prompt is placed on the last row (Warp-style).
    var promptAtBottom = false
    private var pendingLaunch: (() -> Void)?
    private var hasRealSize: Bool { bounds.width > 20 && bounds.height > 20 }

    private func begin(_ start: () -> Void) {
        // Push blank lines into scrollback: the prompt lands on the last row, and when the window
        // grows the terminal pulls blank lines back down instead of leaving the prompt mid-screen.
        if promptAtBottom {
            feed(text: String(repeating: "\n", count: Self.bottomPadding))
            padLines = Self.bottomPadding
        }
        start()
    }

    /// Insert text as if typed. Multi-line text is wrapped in bracketed-paste markers so programs
    /// like Claude Code and zsh treat it as one paste instead of submitting at the first newline.
    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        if text.contains("\n") {
            send(txt: "\u{1b}[200~" + text + "\u{1b}[201~")
        } else {
            send(txt: text)
        }
    }

    func submit() { send(txt: "\r") }

    func clearScreen() { send(txt: "\u{0c}") }

    func focus() { window?.makeFirstResponder(self) }

    // MARK: Appearance

    func applyAppearance(_ settings: BridgeSettings) {
        font = Self.font(settings.appearance)
        copyOnSelect = settings.terminal.copyOnSelect
        autocompleteEnabled = settings.terminal.autocomplete
        if !autocompleteEnabled { ghost.dismiss() }
        promptAtBottom = settings.terminal.promptAtBottom
        optionAsMetaKey = settings.terminal.optionIsMeta
        allowMouseReporting = settings.terminal.mouseReporting
        setCursorStyle(Self.cursorStyle(settings.appearance))
        let theme = TerminalTheme.resolve(settings.appearance.theme)
        nativeBackgroundColor = theme.background
        nativeForegroundColor = theme.foreground
        ghost.font = font
        ghost.color = theme.foreground
        caretColor = theme.cursor
        selectedTextBackgroundColor = theme.selection
        installColors(theme.ansi)
        (superview as? PaddedSurface)?.layer?.backgroundColor = theme.background.cgColor
        needsDisplay = true
    }

    func setFontSize(_ size: CGFloat) {
        font = NSFont(descriptor: font.fontDescriptor, size: size) ?? font
    }

    static func font(_ a: BridgeSettings.Appearance) -> NSFont {
        NSFont(name: a.fontName, size: a.fontSize) ?? NSFont.monospacedSystemFont(ofSize: a.fontSize, weight: .regular)
    }

    static func decscusr(_ a: BridgeSettings.Appearance) -> Int {
        switch (a.cursorStyle, a.cursorBlink) {
        case (.block, true): return 1
        case (.block, false): return 2
        case (.underline, true): return 3
        case (.underline, false): return 4
        case (.bar, true): return 5
        case (.bar, false): return 6
        }
    }

    static func cursorStyle(_ a: BridgeSettings.Appearance) -> CursorStyle {
        switch (a.cursorStyle, a.cursorBlink) {
        case (.bar, true): return .blinkBar
        case (.bar, false): return .steadyBar
        case (.block, true): return .blinkBlock
        case (.block, false): return .steadyBlock
        case (.underline, true): return .blinkUnderline
        case (.underline, false): return .steadyUnderline
        }
    }

    // MARK: Output tracking

    private func noteOutput() {
        if let pending = pendingInput {
            pendingInput = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.send(txt: pending) }
        }
        surfaceDelegate?.surfaceDidOutput(self)
        scheduleScrollbarRefresh(afterOutput: true)
    }

    // MARK: Scrollbar

    /// Blank lines pushed into scrollback so the first prompt sits on the last row.
    private static let bottomPadding = 400
    /// How many of those lines this surface was given. They are not content: the scrollbar leaves them
    /// out of its range and the view is never allowed to rest inside them.
    private var padLines = 0
    private var padSeen = false
    private var scrollbarLimit = 0
    private var scrollbarRefreshQueued = false
    private var scrollbarOutputRefreshQueued = false
    private let scrollbar = NSScroller(frame: NSRect(x: 0, y: 0, width: 16, height: 100))

    /// SwiftTerm's own scroller counts the padding as content and shows an empty track when there is
    /// nothing to scroll, and it is private. So it stays hidden and this one sits in its place.
    private func installScrollbar() {
        scrollbar.scrollerStyle = .legacy
        scrollbar.isHidden = true
        scrollbar.target = self
        scrollbar.action = #selector(scrollbarMoved)
        addSubview(scrollbar)
    }

    private func layoutScrollbar() {
        for case let theirs as NSScroller in subviews where theirs !== scrollbar {
            theirs.isHidden = true
            scrollbar.controlSize = theirs.controlSize
            scrollbar.frame = theirs.frame
        }
    }

    /// Output can arrive thousands of times a second and reading the scroll state copies the visible
    /// rows, so output refreshes are spaced out. Scrolling refreshes on the next turn of the run loop.
    private func scheduleScrollbarRefresh(afterOutput: Bool = false) {
        if afterOutput {
            guard !scrollbarOutputRefreshQueued else { return }
            scrollbarOutputRefreshQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.scrollbarOutputRefreshQueued = false
                self?.refreshScrollbar()
            }
        } else {
            guard !scrollbarRefreshQueued else { return }
            scrollbarRefreshQueued = true
            DispatchQueue.main.async { [weak self] in
                self?.scrollbarRefreshQueued = false
                self?.refreshScrollbar()
            }
        }
    }

    private struct ScrollRange {
        /// Rows are absolute: counted from the first line this terminal ever held.
        var minTop: Int, maxTop: Int, top: Int, rows: Int
        /// First row of real output while the padding is still in scrollback.
        var contentTop: Int
    }

    /// The scrollable range, or nil when there is nothing to scroll (a full-screen program, or output
    /// shorter than the screen). Never call from a SwiftTerm delegate callback: it takes the terminal lock.
    private func scrollRange() -> ScrollRange? {
        guard let snap = terminalContentSnapshot(region: .viewport) else { return nil }
        let rows = snap.inputState.dimensions.rows
        let top = snap.capturedRange.lowerBound, maxTop = snap.liveTopRow
        guard rows > 0, !snap.inputState.isAlternateBuffer else { return nil }
        if padLines > 0 {
            if maxTop + rows > padLines { padSeen = true }
            else if padSeen { padLines = 0 }   // scrollback was cleared (clear, reset): the padding went with it
        }
        // Lines already dropped off the top of a full scrollback. Exact while the thumb size is not
        // clamped by SwiftTerm (under about 100 screens of history), estimated from the limit after that.
        let thumb = scrollThumbsize
        let trimmed = thumb > 0.0101 ? maxTop + rows - Int((CGFloat(rows) / thumb).rounded()) : maxTop - scrollbarLimit
        let minTop = min(max(padLines, trimmed, 0), maxTop)
        guard maxTop > minTop else { return nil }
        return ScrollRange(minTop: minTop, maxTop: maxTop, top: top, rows: rows, contentTop: min(padLines, maxTop))
    }

    private func scroll(from top: Int, to target: Int) {
        if target < top { scrollUp(lines: top - target) } else if target > top { scrollDown(lines: target - top) }
    }

    private func refreshScrollbar() {
        guard let r = scrollRange() else {
            scrollbar.isHidden = true
            return
        }
        // Scrolled up into the padding: bring the view back to the first real line.
        if r.top < r.contentTop { scroll(from: r.top, to: r.contentTop) }
        let span = r.maxTop - r.minTop
        scrollbar.isHidden = false
        scrollbar.isEnabled = true
        scrollbar.knobProportion = CGFloat(r.rows) / CGFloat(r.rows + span)
        scrollbar.doubleValue = Double(min(max(r.top, r.minTop), r.maxTop) - r.minTop) / Double(span)
    }

    @objc private func scrollbarMoved() {
        guard let r = scrollRange() else { return }
        let page = max(1, r.rows - 1)
        switch scrollbar.hitPart {
        case .knob, .knobSlot:
            scroll(from: r.top, to: r.minTop + Int((scrollbar.doubleValue * Double(r.maxTop - r.minTop)).rounded()))
        case .decrementPage:
            scroll(from: r.top, to: max(r.minTop, r.top - page))
        case .incrementPage:
            scroll(from: r.top, to: min(r.maxTop, r.top + page))
        default:
            break
        }
        scheduleScrollbarRefresh()
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        scheduleScrollbarRefresh()
    }

    // MARK: Copy

    /// Clipboard change count the last time Bridge looked at it. A change shortly after a mouse release
    /// or a forwarded ⌘C is the running program's own copy.
    private var clipBaseline = NSPasteboard.general.changeCount

    /// What the running program last copied from its own selection. Programs that take the mouse
    /// (Claude Code in fullscreen mode) draw and copy their selection themselves, and drop the
    /// highlight when ⌘C reaches them. While this is set, ⌘C is answered here instead.
    private var programCopy: String?

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if copyOnSelect { copySelection() }
        watchForProgramCopy()
    }

    override func copy(_ sender: Any) {
        copySelection()
    }

    private func copySelection() {
        guard let text = getSelection(), !text.isEmpty else { return }
        writeClipboard(Self.reflowed(text, columns: ptyColumns ?? 80))
    }

    /// Plain text always; HTML as well when the text holds a list, so Teams, Outlook and Notes paste
    /// real bullets. Terminals and editors keep taking the plain flavour.
    private func writeClipboard(_ plain: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let html = Self.html(plain) {
            pb.declareTypes([.html, .string], owner: nil)
            pb.setString(html, forType: .html)
        }
        pb.setString(plain, forType: .string)
        clipBaseline = pb.changeCount
    }

    private func watchForProgramCopy() {
        for delay in [0.05, 0.2, 0.5, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.adoptProgramCopy() }
        }
    }

    /// The program copied its own selection (OSC 52 or pbcopy): remember it, and add the list HTML.
    private func adoptProgramCopy() {
        let pb = NSPasteboard.general
        guard pb.changeCount != clipBaseline, NSApp.isActive, window?.firstResponder === self else { return }
        clipBaseline = pb.changeCount
        guard !selectionActive, pb.string(forType: .html) == nil,
              let text = pb.string(forType: .string), !text.isEmpty else { return }
        programCopy = text
        if Self.html(text) != nil { writeClipboard(text) }
    }

    /// ⌘C with no selection of Bridge's own. Returns true when the key should not reach the program.
    private func interceptProgramCopyKey() -> Bool {
        if let held = programCopy {
            if NSPasteboard.general.string(forType: .string) != held { writeClipboard(held) }
            return true
        }
        clipBaseline = NSPasteboard.general.changeCount
        watchForProgramCopy()
        return false
    }

    /// HTML for text that contains a list, nil otherwise. Bullets and numbers become nested
    /// `<ul>` / `<ol>`; every other line stays a paragraph line.
    static func html(_ text: String) -> String? {
        struct Line { let indent: Int; let ordered: Bool?; let body: String }   // ordered nil: not a list item
        let gutter: Set<Character> = [" ", "\t", "│", "┃", "▎", "▏", "▌", "⎿", "⏺"]
        func parse(_ raw: String) -> Line {
            let rest = raw.drop(while: { gutter.contains($0) })
            let indent = raw.count - rest.count
            for marker in ["- ", "* ", "• ", "– ", "— ", "◦ ", "▪ ", "· "] where rest.hasPrefix(marker) {
                return Line(indent: indent, ordered: false, body: rest.dropFirst(marker.count).trimmingCharacters(in: .whitespaces))
            }
            let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
            let after = rest.dropFirst(digits.count)
            if (1...3).contains(digits.count), after.hasPrefix(". ") || after.hasPrefix(") ") {
                return Line(indent: indent, ordered: true, body: after.dropFirst(2).trimmingCharacters(in: .whitespaces))
            }
            return Line(indent: indent, ordered: nil, body: rest.trimmingCharacters(in: .whitespaces))
        }
        func escaped(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let lines = text.components(separatedBy: "\n").map(parse)
        guard lines.contains(where: { $0.ordered != nil && !$0.body.isEmpty }) else { return nil }

        var out = ""
        var open: [(indent: Int, tag: String)] = []   // lists still open, each with an open <li>
        var paragraph: [String] = []
        var afterBlank = false
        func flushParagraph() {
            if !paragraph.isEmpty { out += "<p>" + paragraph.joined(separator: "<br>") + "</p>" }
            paragraph = []
        }
        func closeLists(deeperThan indent: Int) {
            while let last = open.last, last.indent > indent {
                out += "</li></\(last.tag)>"
                open.removeLast()
            }
        }
        for line in lines {
            if line.body.isEmpty { flushParagraph(); afterBlank = true; continue }
            defer { afterBlank = false }
            guard let ordered = line.ordered else {
                if let last = open.last, !afterBlank, line.indent > last.indent {
                    out += " " + escaped(line.body)            // wrapped tail of the item above
                } else {
                    closeLists(deeperThan: -1)
                    paragraph.append(escaped(line.body))
                }
                continue
            }
            flushParagraph()
            let tag = ordered ? "ol" : "ul"
            closeLists(deeperThan: line.indent)
            if let last = open.last, last.indent == line.indent, last.tag == tag {
                out += "</li><li>" + escaped(line.body)
            } else {
                if let last = open.last, last.indent == line.indent { closeLists(deeperThan: line.indent - 1) }
                out += "<\(tag)><li>" + escaped(line.body)
                open.append((line.indent, tag))
            }
        }
        flushParagraph()
        closeLists(deeperThan: -1)
        return "<meta charset=\"utf-8\">" + out
    }

    /// Programs like Claude Code word-wrap their own output with real newlines, so a copied
    /// paragraph arrives as one line per screen row. Join a row to the next when the next row's
    /// first word would not have fit on it, which is what a wrap looks like. Rows with aligned
    /// columns (two or more spaces inside), blank rows and list or heading starts are left alone.
    static func reflowed(_ text: String, columns: Int) -> String {
        let lines = text.components(separatedBy: "\n").map { line -> String in
            var l = Substring(line)
            while l.last == " " { l.removeLast() }
            return String(l)
        }
        guard lines.count > 1 else { return text }
        func body(_ s: String) -> Substring { s.drop(while: { $0 == " " }) }
        func startsBlock(_ s: Substring) -> Bool {
            for marker in ["- ", "* ", "• ", "– ", "⏺", "#", ">", "|", "```", "$ "] where s.hasPrefix(marker) { return true }
            let digits = s.prefix(while: { $0.isNumber })
            if !digits.isEmpty, let after = s.dropFirst(digits.count).first, after == "." || after == ")" { return true }
            return false
        }
        // A selection that starts mid-row has a short first line; its real width is unknown.
        let partialFirst = lines[0].first != " " && lines.dropFirst().contains { $0.first == " " }
        var out: [String] = []
        var current = lines[0]
        var previous = lines[0]
        for i in 1..<lines.count {
            let next = lines[i]
            let nextBody = body(next)
            let prevBody = body(previous)
            let word = nextBody.prefix(while: { $0 != " " })
            let filled = previous.count + 1 + word.count > columns - 6 || (i == 1 && partialFirst)
            let join = filled && !prevBody.isEmpty && !nextBody.isEmpty && !startsBlock(nextBody)
                && !prevBody.hasPrefix("```") && !prevBody.contains("  ") && !nextBody.contains("  ")
            if join {
                current += " " + nextBody
            } else {
                out.append(current)
                current = next
            }
            previous = next
        }
        out.append(current)
        return out.joined(separator: "\n")
    }

    // MARK: Events (from SurfaceBridge)

    fileprivate func titleChanged(_ title: String) { surfaceDelegate?.surfaceTitleChanged(self, title: title) }

    fileprivate func directoryChanged(_ directory: String?) {
        if let d = directory, d.hasPrefix("bridge://") {
            if let l = CommandLine.parse(d) { lineChanged(l) }
            else if let ran = RanCommand.parse(d) { SuggestionEngine.shared.record(ran.command, in: ran.directory) }
            return
        }
        // The zsh hook reports the directory from precmd, i.e. a fresh prompt on a fresh last row.
        promptRows = 1
        ghost.dismiss()
        var path = directory
        if let d = directory, d.hasPrefix("file://"), let url = URL(string: d) { path = url.path }
        currentDirectory = path
        surfaceDelegate?.surfaceDirectoryChanged(self, path: path)
    }

    fileprivate func exited(_ code: Int32?) { surfaceDelegate?.surfaceProcessExited(self, code: code) }

    override func mouseDown(with event: NSEvent) {
        onFocus?()
        programCopy = nil
        clipBaseline = NSPasteboard.general.changeCount
        super.mouseDown(with: event)
    }

    // MARK: Autocomplete (Warp-style)

    /// Screen rows the shell's command line has grown to during this prompt. zle scrolls the screen up to
    /// make room for a multi-line (or wrapped) line but never scrolls it back down, so the first row of the
    /// prompt stays wherever the tallest edit put it until the next prompt. The prompt block chrome uses
    /// this to sit above the whole line instead of painting over it (large pastes used to vanish under it).
    private(set) var promptRows = 1 {
        didSet { if promptRows != oldValue { onPromptRowsChanged?() } }
    }
    var onPromptRowsChanged: (() -> Void)?

    /// Column count the shell sees, straight from the pty (what zle wraps against).
    private var ptyColumns: Int? {
        guard let p = process, p.running, p.childfd >= 0 else { return nil }
        var ws = winsize()
        guard ioctl(p.childfd, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 else { return nil }
        return Int(ws.ws_col)
    }

    private func lineChanged(_ l: CommandLine) {
        guard l != line else { return }
        line = l
        let cols = max(1, ptyColumns ?? 80)
        var rows = 0
        for part in l.buffer.split(separator: "\n", omittingEmptySubsequences: false) {
            rows += max(1, Int((Double(part.count) / Double(cols)).rounded(.up)))
        }
        promptRows = max(promptRows, rows)
        guard autocompleteEnabled, foregroundProgram == nil else { ghost.dismiss(); return }
        let cwd = shellWorkingDirectory ?? currentDirectory
        let items = SuggestionEngine.shared.suggestions(for: l, cwd: cwd)
        ghost.present(items, line: l, caret: caretFrame, maxWidth: bounds.width)
    }

    private func accept(_ s: Suggestion) {
        var text = String(repeating: "\u{7f}", count: s.erase)
        text += s.insert
        send(txt: text)
        ghost.dismiss()
        focus()
    }

    /// SwiftTerm's keyDown isn't overridable, so keys are taken off the event stream before it sees them.
    private nonisolated(unsafe) var keyMonitor: Any?

    /// Timestamp of the last bare Esc press, for the double-Esc "clear line" gesture.
    private var lastEscape: TimeInterval = 0

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, self.window?.firstResponder === self else { return event }
            // ⌘C while the program holds the selection: it has already copied it, and sending the key
            // on would only make it drop its highlight.
            if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               event.charactersIgnoringModifiers == "c", !self.selectionActive {
                return self.interceptProgramCopyKey() ? nil : event
            }
            self.programCopy = nil
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
            if self.ghost.isShowing, let s = self.ghost.suggestion {
                switch event.keyCode {
                case 48, 124: self.accept(s); return nil          // tab, →: take the ghost text
                case 53: self.ghost.dismiss(); return nil         // esc
                case 36: self.ghost.dismiss(); return event       // return: run the line as typed
                default: break
                }
            }
            if event.keyCode == 53 {                              // esc
                if event.timestamp - self.lastEscape < 0.5 {
                    // Second Esc within half a second: clear whatever is typed on the line.
                    // ^U is kill-whole-line in zsh and "delete to line start" in Claude Code.
                    self.lastEscape = 0
                    self.send(txt: "\u{15}")
                    return nil
                }
                self.lastEscape = event.timestamp
            } else {
                self.lastEscape = 0
            }
            return event
        }
    }

    deinit {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
    }

    override func layout() {
        super.layout()
        if let p = pendingLaunch, hasRealSize { pendingLaunch = nil; begin(p) }
        if ghost.isShowing { ghost.move(to: caretFrame) }
        layoutScrollbar()
        scheduleScrollbarRefresh()
    }

    // MARK: Grid re-sync after resizes

    /// SwiftTerm queues grid resizes during a live drag and applies them on the render loop's next frame,
    /// and nothing flushes that queue when the drag ends. If a programmatic resize (Magnet snap, tiling)
    /// lands in between, the stale queued size is applied afterwards and the pty keeps the old column
    /// count, so lines run off the right edge. Re-applying the frame outside a live resize is synchronous
    /// and overwrites the stale value; it is a no-op when the grid is already right.
    private var resyncWork: DispatchWorkItem?

    private func scheduleGridResync() {
        resyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.inLiveResize, self.hasRealSize else { return }
            self.setFrameSize(self.frame.size)
        }
        resyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleGridResync()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        if let w = window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResize(_:)),
                                                   name: NSWindow.didResizeNotification, object: w)
        }
    }

    @objc private func windowDidResize(_ note: Notification) { scheduleGridResync() }

    // MARK: Drag & drop (files → escaped paths, images → saved to disk, text → typed)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return .copy }
        if pb.availableType(from: [.png, .tiff, .string]) != nil { return .copy }
        return []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        var paths: [String] = []
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            paths = urls.map(\.path)
        } else if let image = Self.droppedImageData(pb), let saved = Self.saveDroppedImage(image) {
            paths = [saved]
        } else if let text = pb.string(forType: .string), !text.isEmpty {
            send(txt: text)
            focus()
            return true
        }
        guard !paths.isEmpty else { return false }
        send(txt: paths.map(SuggestionEngine.shellEscape).joined(separator: " ") + " ")
        focus()
        return true
    }

    private static func droppedImageData(_ pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png) { return png }
        if let tiff = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff) {
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    private static func saveDroppedImage(_ data: Data) -> String? {
        let dir = BridgePaths.appSupport.appendingPathComponent("drops", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("image-\(f.string(from: Date())).png")
        return (try? data.write(to: url)) != nil ? url.path : nil
    }

    // MARK: Foreground process

    /// Name of the program currently in the foreground of this PTY, or nil when it's just the shell at a prompt.
    /// The shell's current directory straight from the kernel; works for any shell, no hooks needed.
    var shellWorkingDirectory: String? {
        guard let p = process, p.running, p.shellPid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(p.shellPid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    var foregroundProgram: String? {
        guard let pgid = foregroundPid else { return nil }
        var buf = [CChar](repeating: 0, count: 1024)
        let n = proc_name(pgid, &buf, UInt32(buf.count))
        guard n > 0 else { return "a process" }
        return String(cString: buf)
    }

    /// PID of the foreground process group leader, or nil when the shell itself is in the foreground.
    var foregroundPid: pid_t? {
        guard let p = process, p.running else { return nil }
        let fd = p.childfd
        guard fd >= 0 else { return nil }
        let pgid = tcgetpgrp(fd)
        guard pgid > 0, pgid != p.shellPid else { return nil }
        return pgid
    }

    /// The foreground process and its full argv (e.g. `["claude", "--chrome"]`).
    var foregroundProcess: (pid: pid_t, args: [String])? {
        guard let pid = foregroundPid, let args = ProcessArgs.arguments(of: pid) else { return nil }
        return (pid, args)
    }
}

/// Reads another process's argv via `KERN_PROCARGS2`.
enum ProcessArgs {
    static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }        // exec path
        while i < size, buf[i] == 0 { i += 1 }        // padding
        var args: [String] = []
        while args.count < argc, i < size {
            var j = i
            while j < size, buf[j] != 0 { j += 1 }
            args.append(String(decoding: buf[i..<j], as: UTF8.self))
            i = j + 1
        }
        return args.isEmpty ? nil : args
    }

    /// The process's environment (the strings that follow argv in `KERN_PROCARGS2`). Same-user processes only.
    static func environment(of pid: pid_t) -> [String: String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }        // exec path
        while i < size, buf[i] == 0 { i += 1 }        // padding
        var seen = 0
        var env: [String: String] = [:]
        while i < size {
            var j = i
            while j < size, buf[j] != 0 { j += 1 }
            if j == i { break }                        // empty string ends the block
            if seen >= argc {
                let s = String(decoding: buf[i..<j], as: UTF8.self)
                if let eq = s.firstIndex(of: "=") { env[String(s[..<eq])] = String(s[s.index(after: eq)...]) }
            }
            seen += 1
            i = j + 1
        }
        return env
    }
}

/// Receives SwiftTerm process callbacks and forwards them to the surface.
@MainActor
private final class SurfaceBridge: LocalProcessTerminalViewDelegate {
    unowned let owner: TerminalSurface
    init(owner: TerminalSurface) { self.owner = owner }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) { owner.titleChanged(title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { owner.directoryChanged(directory) }
    func processTerminated(source: TerminalView, exitCode: Int32?) { owner.exited(exitCode) }
}

struct TerminalTheme {
    var background: NSColor
    var foreground: NSColor
    var cursor: NSColor
    var selection: NSColor
    var ansi: [SwiftTerm.Color]

    static func resolve(_ mode: ThemeMode) -> TerminalTheme {
        let dark: Bool
        switch mode {
        case .light: dark = false
        case .dark: dark = true
        case .system: dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        return dark ? .dark : .light
    }

    private static func c(_ hex: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(red: UInt16((hex >> 16) & 0xff) * 257, green: UInt16((hex >> 8) & 0xff) * 257, blue: UInt16(hex & 0xff) * 257)
    }
    private static func ns(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    /// Light theme modelled on Warp's default "Light".
    static let light = TerminalTheme(
        background: ns(0xFFFFFF), foreground: ns(0x1F2328), cursor: ns(0x0A84FF), selection: ns(0xB4D5FE),
        ansi: [c(0x1F2328), c(0xCF222E), c(0x116329), c(0x9A6700), c(0x0969DA), c(0x8250DF), c(0x1B7C83), c(0x6E7781),
               c(0x57606A), c(0xA40E26), c(0x1A7F37), c(0x7D4E00), c(0x218BFF), c(0xA475F9), c(0x3192AA), c(0x8C959F)]
    )

    static let dark = TerminalTheme(
        background: ns(0x1C1C1E), foreground: ns(0xE6E6E6), cursor: ns(0x4DA3FF), selection: ns(0x3A5A8C),
        ansi: [c(0x1C1C1E), c(0xFF5F57), c(0x3FB950), c(0xD29922), c(0x58A6FF), c(0xBC8CFF), c(0x39C5CF), c(0xC9D1D9),
               c(0x6E7681), c(0xFF7B72), c(0x56D364), c(0xE3B341), c(0x79C0FF), c(0xD2A8FF), c(0x56D4DD), c(0xF0F6FC)]
    )
}
