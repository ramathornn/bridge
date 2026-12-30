import AppKit
import SwiftUI

/// One entry in a tab's activity history: something the user asked, or a message Claude ended a turn with.
struct ActivityItem: Identifiable, Sendable, Equatable {
    /// `note` is what Claude says between tool calls, before the turn ends, and `step` is one tool call
    /// in a few words. The phone remote shows both; the panel does not.
    enum Kind: Sendable { case prompt, reply, note, step }
    let id: String
    let kind: Kind
    let text: String
    let date: Date?
}

/// Reads Claude Code's own session transcripts (`<config dir>/projects/<folder>/<session id>.jsonl`).
/// The messages Claude writes to the user are stored there apart from tool calls, diffs and subagent
/// output, so nothing has to be scraped from the terminal.
enum ActivityTranscript {
    static func locate(sessionId: String, configDir: String?) -> URL? {
        let fm = FileManager.default
        let base = configDir.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let projects = base.appendingPathComponent("projects")
        guard let dirs = try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        for dir in dirs {
            let file = dir.appendingPathComponent("\(sessionId).jsonl")
            if fm.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    /// Parses the complete lines after `offset`; returns the new items and the offset to continue from.
    static func read(url: URL, from offset: UInt64) -> (items: [ActivityItem], offset: UInt64) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size < offset ? 0 : offset          // file was replaced: start over
        guard size > start, (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty,
              let lastNewline = data.lastIndex(of: 0x0A) else { return ([], start) }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let userTag = Data(#""type":"user""#.utf8), assistantTag = Data(#""type":"assistant""#.utf8)

        var items: [ActivityItem] = []
        var lineStart = data.startIndex
        while lineStart <= lastNewline {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? lastNewline
            let line = data[lineStart..<lineEnd]
            lineStart = lineEnd + 1
            // Most lines are tool traffic and request records; skip them without parsing.
            guard line.range(of: userTag) != nil || line.range(of: assistantTag) != nil,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let item = item(from: obj, formatter: formatter) else { continue }
            items.append(item)
        }
        return (items, start + UInt64(lastNewline - data.startIndex + 1))
    }

    private static func item(from obj: [String: Any], formatter: ISO8601DateFormatter) -> ActivityItem? {
        guard let type = obj["type"] as? String, type == "user" || type == "assistant",
              obj["isSidechain"] as? Bool != true, obj["isMeta"] as? Bool != true,
              obj["isCompactSummary"] as? Bool != true,
              let message = obj["message"] as? [String: Any] else { return nil }

        var text = ""
        if let s = message["content"] as? String {
            text = s
        } else if let blocks = message["content"] as? [[String: Any]] {
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let date = (obj["timestamp"] as? String).flatMap { formatter.date(from: $0) }
        let id = obj["uuid"] as? String ?? UUID().uuidString
        if text.isEmpty, type == "assistant", let blocks = message["content"] as? [[String: Any]],
           let tool = blocks.first(where: { $0["type"] as? String == "tool_use" }), let label = step(tool) {
            return ActivityItem(id: id, kind: .step, text: label, date: date)
        }
        guard !text.isEmpty else { return nil }

        let kind: ActivityItem.Kind
        if type == "assistant" {
            // Only the message that ends a turn; narration between tool calls stays in the terminal.
            kind = message["stop_reason"] as? String == "end_turn" ? .reply : .note
        } else {
            // Slash-command wrappers, hook output and interrupt markers are not things the user asked.
            let asked = text.withoutPasteTags
            guard !asked.isEmpty, !asked.hasPrefix("<"), !asked.hasPrefix("[Request interrupted") else { return nil }
            return ActivityItem(id: id, kind: .prompt, text: asked, date: date)
        }
        return ActivityItem(id: id, kind: kind, text: text, date: date)
    }

    /// A tool call as one plain line: what the tool is, then the most telling thing it was given.
    private static func step(_ tool: [String: Any]) -> String? {
        guard var name = tool["name"] as? String, !name.isEmpty else { return nil }
        if name.hasPrefix("mcp__"), let last = name.components(separatedBy: "__").last, !last.isEmpty {
            name = last.replacingOccurrences(of: "_", with: " ")
        }
        let input = tool["input"] as? [String: Any] ?? [:]
        var what = ""
        if let path = (input["file_path"] ?? input["notebook_path"]) as? String {
            what = (path as NSString).lastPathComponent
        } else {
            for key in ["description", "pattern", "query", "url", "skill", "command", "prompt"] {
                if let value = input[key] as? String, !value.isEmpty { what = value; break }
            }
        }
        what = what.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if what.count > 90 { what = what.prefix(90) + "…" }
        return what.isEmpty ? name : "\(name) · \(what)"
    }
}

/// The activity history of one terminal session. Follows whichever Claude Code session is running
/// there and keeps what it has already collected when that session ends or is replaced.
@MainActor
@Observable
final class ActivityFeed {
    private(set) var items: [ActivityItem] = []
    @ObservationIgnored private var sessionId: String?
    @ObservationIgnored private var configDir: String?
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var offset: UInt64 = 0
    @ObservationIgnored private var seen = Set<String>()
    @ObservationIgnored private var loading = false

    func refresh(surface: TerminalSurface) {
        guard !loading else { return }
        if let claude = ClaudeResume.detect(in: surface), let id = claude.sessionId, id != sessionId {
            sessionId = id
            configDir = claude.configDir
            url = nil
            offset = 0
        }
        guard let id = sessionId else { return }
        loading = true
        let known = url, from = offset, dir = configDir
        Task.detached(priority: .utility) {
            let file = known ?? ActivityTranscript.locate(sessionId: id, configDir: dir)
            let result = file.map { ActivityTranscript.read(url: $0, from: from) }
            await MainActor.run {
                self.loading = false
                guard let file, let result else { return }
                self.url = file
                self.offset = result.offset
                let fresh = result.items.filter { self.seen.insert($0.id).inserted }
                if !fresh.isEmpty { self.items.append(contentsOf: fresh) }
            }
        }
    }
}

// MARK: - Panel

/// A request and the messages Claude finished with while working on it.
private struct ActivityTurn: Identifiable {
    let id: String
    var prompt: ActivityItem?
    var replies: [ActivityItem] = []

    static func group(_ items: [ActivityItem]) -> [ActivityTurn] {
        var turns: [ActivityTurn] = []
        for item in items {
            switch item.kind {
            case .prompt:
                // A message sent while Claude was still working belongs to the turn in progress.
                if let last = turns.last, last.replies.isEmpty, last.prompt != nil { continue }
                turns.append(ActivityTurn(id: item.id, prompt: item))
            case .note, .step:
                continue
            case .reply:
                if turns.isEmpty { turns.append(ActivityTurn(id: item.id)) }
                turns[turns.count - 1].replies.append(item)
            }
        }
        return turns.filter { !$0.replies.isEmpty }
    }
}

struct ActivityPanel: View {
    static let width: CGFloat = 360
    var workspace: Workspace
    /// Puts a follow-up question about the given text into the tab's prompt, without sending it.
    var onAsk: (String) -> Void
    var onClose: () -> Void

    var body: some View {
        let tab = workspace.selectedTab
        let turns = ActivityTurn.group(tab?.activeSession.activity.items ?? [])
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Activity").font(.system(size: 13, weight: .semibold))
                Text(tab?.title ?? "").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Hide activity  ⇧⌘I")
            }
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(height: 34)
            Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
            if turns.isEmpty {
                VStack(spacing: 6) {
                    Text("No activity yet").font(.system(size: 13, weight: .medium))
                    Text("When Claude finishes something in this tab, its summary lands here.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(turns.reversed()) { turn in
                            VStack(alignment: .leading, spacing: 8) {
                                if let prompt = turn.prompt {
                                    Text(prompt.text.replacingOccurrences(of: "\n", with: " "))
                                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                        .lineLimit(2).padding(.horizontal, 2)
                                        .help(prompt.text)
                                }
                                ForEach(turn.replies.reversed()) { ActivityTile(item: $0, onAsk: onAsk) }
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 1) }
    }
}

/// One paragraph, list item or code line of a message, rendered for reading rather than as terminal text.
private struct ActivityBlock: Identifiable {
    let id: Int
    var text: AttributedString
    var plain: String
    var code = false
    var heading = false
    var indent: CGFloat = 0

    static func parse(_ source: String) -> [ActivityBlock] {
        var blocks: [ActivityBlock] = []
        var inCode = false
        for raw in source.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); continue }
            if trimmed.isEmpty { continue }
            if inCode {
                blocks.append(ActivityBlock(id: blocks.count, text: AttributedString(raw), plain: trimmed, code: true))
                continue
            }
            var line = trimmed
            var heading = false
            if line.hasPrefix("#") {
                line = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                heading = true
            }
            let leading = raw.prefix { $0 == " " }.count
            var bullet = false
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)); bullet = true }
            var text = (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(line)
            let plain = String(text.characters)
            if bullet { text = AttributedString("•  ") + text }
            blocks.append(ActivityBlock(id: blocks.count, text: text, plain: plain, heading: heading,
                                        indent: CGFloat(min(leading, 8)) * 4))
        }
        return blocks
    }
}

private struct ActivityTile: View {
    private static let collapsedBlocks = 3
    var item: ActivityItem
    var onAsk: (String) -> Void
    @State private var expanded = false

    var body: some View {
        let blocks = ActivityBlock.parse(item.text)
        let shown = expanded ? blocks : Array(blocks.prefix(Self.collapsedBlocks))
        VStack(alignment: .leading, spacing: 2) {
            ForEach(shown) { ActivityBlockRow(block: $0, clamp: !expanded, onAsk: onAsk) }
            HStack(spacing: 10) {
                if let date = item.date {
                    Text(Self.stamp(date)).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                if blocks.count > Self.collapsedBlocks || item.text.count > 320 {
                    Button(expanded ? "Show less" : "Show all") { expanded.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 6).padding(.top, 6)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.045)))
        .contextMenu {
            Button("Copy Message") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.text, forType: .string)
            }
        }
    }

    private static func stamp(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// A line of a tile. Clicking it starts a follow-up question about that line in the terminal prompt.
private struct ActivityBlockRow: View {
    var block: ActivityBlock
    var clamp: Bool
    var onAsk: (String) -> Void
    @State private var hovering = false

    var body: some View {
        Text(block.text)
            .font(block.code ? .system(size: 11.5, design: .monospaced) : .system(size: 13, weight: block.heading ? .semibold : .regular))
            .lineSpacing(3)
            .lineLimit(clamp ? 3 : nil)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, block.indent)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.accentColor.opacity(0.12) : .clear))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { onAsk(block.plain) }
            .help("Click to ask Claude about this")
    }
}
