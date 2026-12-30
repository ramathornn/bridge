import AppKit
import Observation
import SwiftTerm

/// One tool call Claude made, with what it was given and what came back.
struct ToolCall: Identifiable, Sendable, Equatable {
    enum Kind: Sendable { case read, edit, run, search, web, agent, other }
    let id: String
    /// The tool as shown in a row: `Bash`, `Read`, or the last part of an MCP tool's name.
    let name: String
    let kind: Kind
    /// The most telling thing it was given, on one line: a file, a command, a pattern.
    let subject: String
    /// Everything it was given, for the opened row.
    let input: String
    var removed = 0
    var added = 0
    /// Nil while the call is still running (or waiting for permission).
    var result: String?
    var isError = false
    let started: Date?
    var finished: Date?

    var pending: Bool { result == nil }

    /// What the row says on its right-hand side.
    var outcome: String {
        guard let result else { return "working" }
        if isError { return "failed" }
        if kind == .edit, added + removed > 0 { return "+\(added) -\(removed)" }
        let lines = result.isEmpty ? 0 : result.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        return lines == 0 ? "no output" : lines == 1 ? "1 line" : "\(lines) lines"
    }
}

/// A piece of the conversation: something the user asked, something Claude said, or a run of tool calls
/// with nothing said in between.
struct TranscriptEntry: Identifiable, Sendable, Equatable {
    enum Kind: Sendable { case prompt, text, tools }
    let id: String
    let kind: Kind
    var text = ""
    var calls: [ToolCall] = []

    var pending: Bool { calls.contains { $0.pending } }

    /// The run in words: "Read 3 files, edited 2, ran 1 command".
    var summary: String {
        var order: [ToolCall.Kind] = []
        var count: [ToolCall.Kind: Int] = [:]
        var files: [ToolCall.Kind: Set<String>] = [:]
        for c in calls {
            if count[c.kind] == nil { order.append(c.kind) }
            count[c.kind, default: 0] += 1
            files[c.kind, default: []].insert(c.subject)
        }
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let parts: [String] = order.map { kind in
            let n = count[kind] ?? 0
            switch kind {
            case .read: return "read " + plural(files[kind]?.count ?? n, "file")
            case .edit: return "edited " + plural(files[kind]?.count ?? n, "file")
            case .run: return "ran " + plural(n, "command")
            case .search: return "searched the code"
            case .web: return "searched the web"
            case .agent: return "ran " + plural(n, "agent")
            case .other: return "used " + plural(n, "tool")
            }
        }
        let s = parts.joined(separator: ", ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// What the call in progress is doing: "Editing databases.vue".
    var doing: String {
        guard let c = calls.last(where: { $0.pending }) ?? calls.last else { return "" }
        switch c.kind {
        case .read: return "Reading \(c.subject)"
        case .edit: return "Editing \(c.subject)"
        case .run: return "Running \(c.subject)"
        case .search: return "Searching for \(c.subject)"
        case .web: return "Searching the web"
        case .agent: return "Running an agent"
        case .other: return "Using \(c.name)"
        }
    }

    var duration: String? {
        guard let start = calls.first?.started, let end = calls.compactMap(\.finished).max() else { return nil }
        let s = max(0, Int(end.timeIntervalSince(start).rounded()))
        return s < 60 ? "\(s)s" : "\(s / 60)m \(s % 60)s"
    }
}

enum TranscriptEvent: Sendable {
    /// `message` is the session-file line it came from and `parent` the line that one answers.
    case prompt(id: String, text: String, message: String, parent: String)
    case text(id: String, text: String)
    case call(ToolCall)
    case result(id: String, text: String, isError: Bool, date: Date?)
    case interrupted
    /// Claude Code's queue of messages sent while it was busy: `enqueue`, `dequeue`, `remove`, `popAll`.
    case queue(operation: String, id: String, text: String)
}

/// Reads the whole conversation, tool calls and their output included, from Claude Code's session file.
enum TranscriptReader {
    /// A session file can run to hundreds of megabytes, so it is read a piece at a time.
    static let chunkBytes = 16 * 1_048_576

    /// Parses every complete line after `offset`, however long the file; returns the offset to continue from.
    static func read(url: URL, from offset: UInt64) -> (events: [TranscriptEvent], offset: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var position = size < offset ? 0 : offset          // file was replaced: start over

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let userTag = Data(#""type":"user""#.utf8), assistantTag = Data(#""type":"assistant""#.utf8)
        let queueTag = Data(#""type":"queue-operation""#.utf8)

        var events: [TranscriptEvent] = []
        var want = chunkBytes
        while position < size {
            guard (try? handle.seek(toOffset: position)) != nil,
                  let data = try? handle.read(upToCount: want), !data.isEmpty else { break }
            guard let lastNewline = data.lastIndex(of: 0x0A) else {
                // One line longer than the piece (a pasted image, say): take a bigger piece, or
                // wait for the rest of the line if this is the end of the file.
                if data.count < want { break }
                want *= 4
                continue
            }
            autoreleasepool {
                var lineStart = data.startIndex
                while lineStart <= lastNewline {
                    let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? lastNewline
                    let line = data[lineStart..<lineEnd]
                    lineStart = lineEnd + 1
                    guard line.range(of: userTag) != nil || line.range(of: assistantTag) != nil || line.range(of: queueTag) != nil,
                          let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    parse(obj, formatter: formatter, into: &events)
                }
            }
            position += UInt64(lastNewline - data.startIndex + 1)
            want = chunkBytes
        }
        return (events, position)
    }

    private static func parse(_ obj: [String: Any], formatter: ISO8601DateFormatter, into events: inout [TranscriptEvent]) {
        if obj["type"] as? String == "queue-operation", let operation = obj["operation"] as? String {
            let text = (obj["content"] as? String ?? "").withoutPasteTags
            events.append(.queue(operation: operation, id: "queued-\(obj["timestamp"] as? String ?? UUID().uuidString)", text: text))
            return
        }
        guard let type = obj["type"] as? String, type == "user" || type == "assistant",
              obj["isSidechain"] as? Bool != true, obj["isMeta"] as? Bool != true,
              obj["isCompactSummary"] as? Bool != true,
              let message = obj["message"] as? [String: Any] else { return }
        let date = (obj["timestamp"] as? String).flatMap { formatter.date(from: $0) }
        let uuid = obj["uuid"] as? String ?? UUID().uuidString
        let parent = obj["parentUuid"] as? String ?? ""

        func prompt(_ raw: String, _ id: String) {
            let text = raw.withoutPasteTags
            if text.hasPrefix("[Request interrupted") { events.append(.interrupted); return }
            // Slash-command wrappers and hook output are not things the user asked.
            guard !text.isEmpty, !text.hasPrefix("<") else { return }
            events.append(.prompt(id: id, text: text, message: uuid, parent: parent))
        }

        if let s = message["content"] as? String {
            if type == "user" { prompt(s, uuid) }
            else if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { events.append(.text(id: uuid, text: s)) }
            return
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return }
        for (i, block) in blocks.enumerated() {
            let id = "\(uuid)-\(i)"
            switch block["type"] as? String {
            case "text":
                guard let text = block["text"] as? String else { continue }
                if type == "user" { prompt(text, id) }
                else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    events.append(.text(id: id, text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            case "tool_use":
                if let call = call(block, date: date) { events.append(.call(call)) }
            case "tool_result":
                guard let callId = block["tool_use_id"] as? String else { continue }
                var text = ""
                if let s = block["content"] as? String { text = s }
                else if let parts = block["content"] as? [[String: Any]] {
                    text = parts.map { ($0["text"] as? String) ?? "[\(($0["type"] as? String) ?? "attachment")]" }.joined(separator: "\n")
                }
                events.append(.result(id: callId, text: text.trimmingCharacters(in: .newlines),
                                      isError: block["is_error"] as? Bool == true, date: date))
            default: continue
            }
        }
    }

    private static func call(_ tool: [String: Any], date: Date?) -> ToolCall? {
        guard let id = tool["id"] as? String, let raw = tool["name"] as? String, !raw.isEmpty else { return nil }
        let input = tool["input"] as? [String: Any] ?? [:]
        var name = raw
        if raw.hasPrefix("mcp__"), let last = raw.components(separatedBy: "__").last, !last.isEmpty {
            name = last.replacingOccurrences(of: "_", with: " ")
        }
        let kind: ToolCall.Kind
        switch raw {
        case "Read", "NotebookRead": kind = .read
        case "Edit", "MultiEdit", "Write", "NotebookEdit": kind = .edit
        case "Bash", "BashOutput", "KillShell": kind = .run
        case "Grep", "Glob", "LS", "ToolSearch": kind = .search
        case "WebSearch", "WebFetch": kind = .web
        case "Agent", "Task": kind = .agent
        default: kind = .other
        }

        var subject = ""
        let path = (input["file_path"] ?? input["notebook_path"]) as? String
        if let path {
            subject = (path as NSString).lastPathComponent
        } else {
            for key in ["command", "pattern", "query", "url", "description", "skill", "prompt"] {
                if let value = input[key] as? String, !value.isEmpty { subject = value; break }
            }
        }
        subject = subject.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if subject.count > 200 { subject = subject.prefix(200) + "…" }

        func lines(_ s: String, _ sign: String) -> String {
            s.components(separatedBy: "\n").map { sign + " " + $0 }.joined(separator: "\n")
        }
        func count(_ s: String) -> Int { s.isEmpty ? 0 : s.components(separatedBy: "\n").count }
        var full = "", removed = 0, added = 0
        if kind == .edit, let path {
            var parts = [path]
            var edits = input["edits"] as? [[String: Any]] ?? []
            if edits.isEmpty { edits = [input] }
            for e in edits {
                if let old = e["old_string"] as? String, !old.isEmpty { parts.append(lines(old, "-")); removed += count(old) }
                if let new = (e["new_string"] ?? e["content"] ?? e["new_source"]) as? String, !new.isEmpty {
                    parts.append(lines(new, "+")); added += count(new)
                }
            }
            full = parts.joined(separator: "\n")
        } else if let command = input["command"] as? String {
            full = command
        } else {
            full = input.keys.sorted().map { key in
                let value = input[key]
                if let s = value as? String { return "\(key): \(s)" }
                if let v = value, JSONSerialization.isValidJSONObject(v),
                   let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys]),
                   let s = String(data: d, encoding: .utf8) { return "\(key): \(s)" }
                return "\(key): \(value.map { "\($0)" } ?? "")"
            }.joined(separator: "\n")
        }
        return ToolCall(id: id, name: name, kind: kind, subject: subject, input: full,
                        removed: removed, added: added, started: date)
    }
}

/// The conversation of the Claude Code session running in one terminal, kept current from its session
/// file. Drives the simple view, where tool calls are folded rows instead of terminal output.
@MainActor
@Observable
final class TranscriptFeed {
    private(set) var entries: [TranscriptEntry] = []
    /// Messages sent while Claude was busy that it has not picked up yet, oldest first.
    private(set) var queued: [TranscriptEntry] = []
    /// Runs the user opened or closed by hand, rows they opened, and rows showing their whole output.
    var openRuns = Set<String>()
    var closedRuns = Set<String>()
    var openCalls = Set<String>()
    var fullCalls = Set<String>()

    @ObservationIgnored private var sessionId: String?
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var offset: UInt64 = 0
    @ObservationIgnored private var seen = Set<String>()
    @ObservationIgnored private var place: [String: (entry: Int, call: Int)] = [:]
    @ObservationIgnored private var loading = false
    /// The message the user sent last: its line in the session file, the line it answers, and its entries.
    @ObservationIgnored private var lastPrompt: (message: String, parent: String, ids: Set<String>)?

    /// True while the last thing in the conversation is a tool call with no result yet.
    var hasPendingCall: Bool { entries.last?.pending ?? false }
    var pendingCallId: String? { entries.last?.calls.first { $0.pending }?.id }

    /// Reads whatever is new. Returns whether a Claude Code session with a known id is running here.
    @discardableResult
    func refresh(surface: TerminalSurface) -> Bool {
        guard let claude = ClaudeResume.detect(in: surface), let id = claude.sessionId else { return false }
        if id != sessionId {
            sessionId = id
            url = nil; offset = 0
            entries = []; queued = []; seen = []; place = [:]; lastPrompt = nil
            openRuns = []; closedRuns = []; openCalls = []; fullCalls = []
        }
        guard !loading else { return true }
        loading = true
        let known = url, from = offset, dir = claude.configDir
        Task.detached(priority: .userInitiated) {
            let file = known ?? ActivityTranscript.locate(sessionId: id, configDir: dir)
            let result = file.map { TranscriptReader.read(url: $0, from: from) }
            await MainActor.run {
                self.loading = false
                guard id == self.sessionId, let file, let result else { return }
                self.url = file
                self.offset = result.offset
                if !result.events.isEmpty { self.apply(result.events) }
            }
        }
        return true
    }

    private func apply(_ events: [TranscriptEvent]) {
        var list = entries
        var waiting = queued
        func closePending() {
            guard let last = list.indices.last, list[last].pending else { return }
            for i in list[last].calls.indices where list[last].calls[i].pending {
                list[last].calls[i].result = "Interrupted"
                list[last].calls[i].isError = true
            }
        }
        for event in events {
            switch event {
            case .prompt(let id, let text, let message, let parent):
                guard seen.insert(id).inserted else { continue }
                closePending()
                if let sent = lastPrompt, sent.message == message {
                    lastPrompt?.ids.insert(id)
                } else {
                    // Escape before Claude answers takes the message back for editing. The session file
                    // keeps it, and the one sent in its place answers the same line: show only that one.
                    if let sent = lastPrompt, sent.parent == parent {
                        while let last = list.last, last.kind == .prompt, sent.ids.contains(last.id) { list.removeLast() }
                    }
                    lastPrompt = (message, parent, [id])
                }
                if let i = waiting.firstIndex(where: { $0.text == text }) { waiting.remove(at: i) }
                list.append(TranscriptEntry(id: id, kind: .prompt, text: text))
            case .text(let id, let text):
                guard seen.insert(id).inserted else { continue }
                list.append(TranscriptEntry(id: id, kind: .text, text: text))
            case .call(let call):
                guard seen.insert(call.id).inserted else { continue }
                if let last = list.indices.last, list[last].kind == .tools {
                    list[last].calls.append(call)
                } else {
                    list.append(TranscriptEntry(id: call.id, kind: .tools, calls: [call]))
                }
                place[call.id] = (list.count - 1, list[list.count - 1].calls.count - 1)
            case .result(let id, let text, let isError, let date):
                guard let p = place[id], list.indices.contains(p.entry), list[p.entry].calls.indices.contains(p.call) else { continue }
                list[p.entry].calls[p.call].result = text
                list[p.entry].calls[p.call].isError = isError
                list[p.entry].calls[p.call].finished = date
            case .interrupted:
                closePending()
            case .queue(let operation, let id, let text):
                switch operation {
                case "enqueue":
                    if seen.insert(id).inserted { waiting.append(TranscriptEntry(id: id, kind: .prompt, text: text)) }
                case "dequeue":
                    if !waiting.isEmpty { waiting.removeFirst() }
                case "remove":
                    if let i = waiting.firstIndex(where: { $0.text == text }) { waiting.remove(at: i) }
                case "popAll":
                    waiting.removeAll()
                default: break
                }
            }
        }
        if waiting != queued { queued = waiting }
        entries = list
    }
}

extension TerminalSurface {
    /// How many rows at the bottom of the screen Claude Code keeps for itself: the input box between
    /// its two rules, the status lines under it, and what it pins above it (token count, recap, the
    /// "working" line). Those rows are left exactly as the terminal draws them. Nil when the box
    /// can't be found. Never call from a SwiftTerm delegate callback: it takes the terminal lock.
    func claudeLiveRows() -> Int? {
        guard let snap = terminalContentSnapshot(region: .viewport) else { return nil }
        let lines = snap.rows.map { $0.text.trimmingCharacters(in: .whitespaces) }
        let rules = lines.indices.filter { i in
            let t = lines[i]
            guard t.count >= 20 else { return false }
            return t.allSatisfy { $0 == "─" } || t.hasPrefix("╭─") || t.hasPrefix("╰─")
        }
        guard var top = rules.last else { return nil }
        // The box has a rule above and below the text being typed; a rule much further up is output.
        if rules.count >= 2, top - rules[rules.count - 2] <= 12 { top = rules[rules.count - 2] }

        // The token count sits right-aligned on the row above the box.
        if top > 0, lines[top - 1].hasSuffix("tokens"), lines[top - 1].first?.isNumber == true { top -= 1 }
        // Above that, after at most one blank row, a block Claude Code redraws in place: it opens
        // with a spinner or recap mark, where conversation text opens with a bullet or a letter.
        var end = top - 1
        if end >= 0, lines[end].isEmpty { end -= 1 }
        if end >= 0, !lines[end].isEmpty {
            var start = end
            while start > 0, !lines[start - 1].isEmpty, end - start < 10 { start -= 1 }
            if let mark = lines[start].first, "·✢✳✶✻✽*※".contains(mark) { top = start }
        }
        return lines.count - top
    }
}

extension String {
    /// A message as the user sent it: Claude Code wraps a pasted block in `<pasted_content id="…">` tags,
    /// and a message that is nothing but a paste would otherwise read as a wrapper and be left out.
    var withoutPasteTags: String {
        replacingOccurrences(of: #"</?pasted_content[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
