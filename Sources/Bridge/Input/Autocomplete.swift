import AppKit

/// What zsh reports about the line being edited (see ShellIntegration's `_bridge_report_line`).
struct CommandLine: Equatable {
    var buffer: String
    var cursor: Int   // character offset

    /// Parses `bridge://line?c=<cursor>&b=<percent-encoded buffer>`.
    static func parse(_ report: String) -> CommandLine? {
        guard report.hasPrefix("bridge://line?"), let q = report.firstIndex(of: "?") else { return nil }
        var cursor = 0
        var buffer = ""
        for pair in report[report.index(after: q)...].split(separator: "&", maxSplits: 1, omittingEmptySubsequences: false) {
            if pair.hasPrefix("c=") { cursor = Int(pair.dropFirst(2)) ?? 0 }
            else if pair.hasPrefix("b=") { buffer = String(pair.dropFirst(2)).removingPercentEncoding ?? "" }
        }
        return CommandLine(buffer: buffer, cursor: min(cursor, buffer.count))
    }
}

/// A command the shell just started, and the folder it ran in (see ShellIntegration's `_bridge_preexec`).
struct RanCommand: Equatable {
    var directory: String
    var command: String

    /// Parses `bridge://ran?d=<percent-encoded folder>&b=<percent-encoded command>`.
    static func parse(_ report: String) -> RanCommand? {
        let prefix = "bridge://ran?d="
        guard report.hasPrefix(prefix) else { return nil }
        let rest = report.dropFirst(prefix.count)
        guard let sep = rest.range(of: "&b=") else { return nil }
        let dir = String(rest[..<sep.lowerBound]).removingPercentEncoding ?? ""
        let cmd = (String(rest[sep.upperBound...]).removingPercentEncoding ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty, !cmd.isEmpty else { return nil }
        return RanCommand(directory: dir, command: cmd)
    }
}

struct Suggestion: Equatable {
    enum Kind { case history, command, directory, file }
    var kind: Kind
    var label: String        // what the row shows
    var detail: String?      // dimmed text after the label (e.g. the rest of a history line)
    var erase: Int           // characters to delete before the cursor
    var insert: String       // text to type in their place
    var keepOpen: Bool       // directory: stay open so the next level can be picked
}

/// Builds Warp-style suggestions for a command line: history, commands on PATH, folders and files.
@MainActor
final class SuggestionEngine {
    static let shared = SuggestionEngine()

    private var history: [String] = []
    private var historyStamp: Date?
    private var commands: [String] = []
    private var commandsLoaded = false

    private static let pathCommands: Set<String> = [
        "cd", "ls", "cat", "open", "code", "cursor", "vim", "nvim", "vi", "nano", "subl", "rm", "cp", "mv", "mkdir", "rmdir",
        "touch", "source", ".", "less", "more", "head", "tail", "bat", "tree", "du", "file", "stat", "chmod", "chown",
        "python", "python3", "node", "bun", "deno", "swift", "ruby", "sh", "zsh", "bash", "tar", "unzip", "zip", "diff",
        "grep", "rg", "find", "fd", "wc", "sort", "claude", "pbcopy", "qlmanage", "xattr", "ln", "cat", "export",
    ]
    private static let builtins = [
        "cd", "ls", "echo", "export", "source", "alias", "unalias", "exit", "pwd", "history", "fg", "bg", "jobs", "kill",
        "set", "unset", "type", "which", "eval", "exec", "read", "test", "true", "false", "clear", "pushd", "popd",
    ]

    func suggestions(for line: CommandLine, cwd: String?) -> [Suggestion] {
        let chars = Array(line.buffer)
        let cursor = min(line.cursor, chars.count)
        let head = String(chars[..<cursor])
        guard !head.trimmingCharacters(in: .whitespaces).isEmpty || head.hasSuffix(" ") else { return [] }

        let (wordStart, word) = currentWord(in: head)
        let before = String(head.prefix(wordStart))
        let isFirstWord = isCommandPosition(before)
        let firstWord = before.split(whereSeparator: { $0 == " " || $0 == "|" || $0 == ";" || $0 == "&" })
            .map(String.init).filter { $0 != "sudo" && !$0.contains("=") }.first

        var out: [Suggestion] = []
        let atEnd = cursor == chars.count

        // History: only when the cursor is at the end and the line has some substance.
        if atEnd, line.buffer.count >= 2 {
            for h in historyMatches(prefix: line.buffer, cwd: cwd).prefix(5) {
                let rest = String(h.dropFirst(line.buffer.count))
                out.append(Suggestion(kind: .history, label: line.buffer, detail: rest, erase: 0, insert: rest, keepOpen: false))
            }
        }

        if isFirstWord, !word.isEmpty, !looksLikePath(word) {
            for c in commandMatches(prefix: word).prefix(8) {
                out.append(Suggestion(kind: .command, label: c, detail: nil, erase: word.count, insert: c + " ", keepOpen: false))
            }
        }

        let wantsPath = looksLikePath(word)
            || (!isFirstWord && (!word.isEmpty || Self.pathCommands.contains(firstWord ?? "")))
            || (isFirstWord && word.hasPrefix("."))
        if wantsPath {
            let onlyDirs = firstWord == "cd" || firstWord == "pushd" || firstWord == "rmdir" || firstWord == "mkdir"
            out += pathMatches(word: word, cwd: cwd, onlyDirectories: onlyDirs).prefix(12)
        }
        return Array(out.prefix(12))
    }

    // MARK: Tokenising

    /// The (start offset, text) of the word the cursor sits in, honouring backslash-escaped spaces.
    private func currentWord(in head: String) -> (Int, String) {
        let chars = Array(head)
        var i = chars.count - 1
        while i >= 0 {
            if chars[i] == " " && (i == 0 || chars[i - 1] != "\\") { break }
            i -= 1
        }
        let start = i + 1
        return (start, String(chars[start...]).replacingOccurrences(of: "\\ ", with: " "))
    }

    private func isCommandPosition(_ before: String) -> Bool {
        let t = before.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return true }
        if t.hasSuffix("|") || t.hasSuffix("&&") || t.hasSuffix("||") || t.hasSuffix(";") || t.hasSuffix("$(") { return true }
        let words = t.split(separator: " ")
        return words.allSatisfy { $0 == "sudo" || $0 == "time" || $0 == "nohup" || $0.contains("=") }
    }

    private func looksLikePath(_ word: String) -> Bool {
        word.hasPrefix("/") || word.hasPrefix("~") || word.hasPrefix("./") || word.hasPrefix("../") || word.contains("/")
    }

    // MARK: History

    /// Commands run in this folder come first (newest first); the shell's global history only fills in after.
    private func historyMatches(prefix: String, cwd: String?) -> [String] {
        reloadHistoryIfNeeded()
        loadFolderHistoryIfNeeded()
        var seen = Set<String>()
        var out: [String] = []
        let local = cwd.flatMap { folderHistory[Self.folderKey($0)] } ?? []
        for h in local.reversed() + history where h.hasPrefix(prefix) && h != prefix && !seen.contains(h) {
            seen.insert(h); out.append(h)
            if out.count >= 20 { break }
        }
        return out
    }

    // MARK: Per-folder history

    /// folder → commands run there, oldest first, no duplicates.
    private var folderHistory: [String: [String]] = [:]
    private var folderHistoryLoaded = false
    private static let perFolderLimit = 400
    private static var folderHistoryFile: URL { BridgePaths.appSupport.appendingPathComponent("folder-history.json") }

    private static func folderKey(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func loadFolderHistoryIfNeeded() {
        guard !folderHistoryLoaded else { return }
        folderHistoryLoaded = true
        guard let data = try? Data(contentsOf: Self.folderHistoryFile),
              let saved = try? JSONDecoder().decode([String: [String]].self, from: data) else { return }
        folderHistory = saved
    }

    /// Remembers that `command` ran in `directory`, so it is suggested first next time in that folder.
    func record(_ command: String, in directory: String) {
        guard !command.hasPrefix(" ") else { return }   // same convention as HIST_IGNORE_SPACE
        loadFolderHistoryIfNeeded()
        let key = Self.folderKey(directory)
        var list = folderHistory[key] ?? []
        list.removeAll { $0 == command }
        list.append(command)
        if list.count > Self.perFolderLimit { list.removeFirst(list.count - Self.perFolderLimit) }
        folderHistory[key] = list
        if let data = try? JSONEncoder().encode(folderHistory) {
            try? data.write(to: Self.folderHistoryFile, options: .atomic)
        }
    }

    private func reloadHistoryIfNeeded() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [String?] = [ProcessInfo.processInfo.environment["HISTFILE"], home.appendingPathComponent(".zsh_history").path,
                          home.appendingPathComponent(".histfile").path, home.appendingPathComponent(".bash_history").path]
        guard let path = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0) }) else { return }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? nil
        if let stamp, stamp == historyStamp { return }
        historyStamp = stamp
        guard let data = FileManager.default.contents(atPath: path) else { return }
        history = Self.parseHistory(data).reversed()
    }

    /// Reads zsh history (extended format, metafied bytes, backslash continuations) newest-last.
    static func parseHistory(_ data: Data) -> [String] {
        // zsh "metafies" bytes >= 0x83 as 0x83 followed by byte ^ 0x20.
        var bytes = [UInt8](); bytes.reserveCapacity(data.count)
        var meta = false
        for b in data {
            if meta { bytes.append(b ^ 0x20); meta = false }
            else if b == 0x83 { meta = true }
            else { bytes.append(b) }
        }
        let text = String(decoding: bytes, as: UTF8.self)
        var out: [String] = []
        var pending: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if pending == nil, line.hasPrefix(": "), let semi = line.firstIndex(of: ";") {
                line = String(line[line.index(after: semi)...])
            }
            if let p = pending { line = p + "\n" + line; pending = nil }
            if line.hasSuffix("\\") { pending = String(line.dropLast()); continue }
            let cmd = line.trimmingCharacters(in: .whitespaces)
            if !cmd.isEmpty { out.append(cmd) }
        }
        return out
    }

    // MARK: Commands

    private func commandMatches(prefix: String) -> [String] {
        if !commandsLoaded { loadCommands() }
        let lower = prefix.lowercased()
        return commands.filter { $0.hasPrefix(prefix) || $0.lowercased().hasPrefix(lower) }
    }

    private func loadCommands() {
        commandsLoaded = true
        var names = Set(Self.builtins)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        var dirs = path.split(separator: ":").map(String.init)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for extra in ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin", "\(home)/.cargo/bin", "\(home)/.npm-global/bin"]
            where !dirs.contains(extra) && FileManager.default.fileExists(atPath: extra) { dirs.append(extra) }
        for dir in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where FileManager.default.isExecutableFile(atPath: dir + "/" + item) { names.insert(item) }
        }
        commands = names.sorted()
    }

    // MARK: Paths

    private func pathMatches(word: String, cwd: String?, onlyDirectories: Bool) -> [Suggestion] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let slash = word.lastIndex(of: "/")
        let dirPart = slash.map { String(word[...$0]) } ?? ""           // "~/Desktop/" or "" (keeps the trailing slash)
        let namePart = slash.map { String(word[word.index(after: $0)...]) } ?? word
        var dir = dirPart
        if dir.hasPrefix("~") { dir = home + dir.dropFirst() }
        if dir.isEmpty { dir = cwd ?? home } else if !dir.hasPrefix("/") { dir = (cwd ?? home) + "/" + dir }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        let lower = namePart.lowercased()
        var dirs: [Suggestion] = [], files: [Suggestion] = []
        for name in entries.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            if name.hasPrefix("."), !namePart.hasPrefix(".") { continue }
            guard namePart.isEmpty || name.lowercased().hasPrefix(lower) else { continue }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: dir + "/" + name, isDirectory: &isDir)
            if onlyDirectories, !isDir.boolValue { continue }
            let escaped = Self.shellEscape(name)
            if isDir.boolValue {
                dirs.append(Suggestion(kind: .directory, label: name + "/", detail: nil, erase: Self.shellEscape(namePart).count,
                                       insert: escaped + "/", keepOpen: true))
            } else {
                files.append(Suggestion(kind: .file, label: name, detail: nil, erase: Self.shellEscape(namePart).count,
                                        insert: escaped + " ", keepOpen: false))
            }
        }
        return dirs + files
    }

    /// Backslash-escapes a path the way Finder drags and Terminal.app do (`My\ File.png`).
    static func shellEscape(_ s: String) -> String {
        var out = ""
        for ch in s {
            if " \t'\"\\()[]{}<>|&;$`*?!#~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }
}

/// Warp-style inline completion: the remainder of the best suggestion drawn after the caret in dimmed text.
/// Accept with Tab or →; keep typing and it refines; Esc hides it until the line changes.
@MainActor
final class GhostText: NSView {
    private(set) var suggestion: Suggestion?
    private var text = ""
    var font: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular) { didSet { needsDisplay = true } }
    var color: NSColor = .labelColor { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // clicks go through to the terminal
    var isShowing: Bool { !isHidden && suggestion != nil }

    /// Shows the first suggestion that extends what's typed (cursor must be at the end of the line).
    @discardableResult
    func present(_ items: [Suggestion], line: CommandLine, caret: NSRect, maxWidth: CGFloat) -> Bool {
        guard line.cursor == line.buffer.count else { dismiss(); return false }
        let typedChars = Array(line.buffer)
        for s in items {
            let typed = String(typedChars.suffix(s.erase))
            guard s.insert.count > typed.count, s.insert.lowercased().hasPrefix(typed.lowercased()) else { continue }
            var rest = String(s.insert.dropFirst(typed.count))
            if let nl = rest.firstIndex(of: "\n") { rest = String(rest[..<nl]) + " …" }
            guard !rest.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            suggestion = s
            text = rest
            let natural = (rest as NSString).size(withAttributes: [.font: font]).width + 2
            let width = max(0, min(natural, maxWidth - caret.minX))
            frame = NSRect(x: caret.minX, y: caret.minY, width: width, height: caret.height)
            isHidden = false
            needsDisplay = true
            return true
        }
        dismiss()
        return false
    }

    func move(to caret: NSRect) { frame.origin = caret.origin; frame.size.height = caret.height }

    func dismiss() { isHidden = true; suggestion = nil; text = "" }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let a = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color.withAlphaComponent(0.4)])
        let h = a.size().height
        a.draw(at: CGPoint(x: 0, y: (bounds.height - h) / 2))
    }
}
