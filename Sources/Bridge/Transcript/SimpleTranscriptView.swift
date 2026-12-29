import AppKit
import SwiftUI

/// The conversation drawn for reading: what was asked, what Claude said, and each run of tool calls
/// folded into one line that opens into a list, each row of which opens into its full output.
struct SimpleTranscriptView: View {
    var feed: TranscriptFeed
    var onDetailed: () -> Void
    private var store = SettingsStore.shared

    init(feed: TranscriptFeed, onDetailed: @escaping () -> Void) {
        self.feed = feed
        self.onDetailed = onDetailed
    }

    var body: some View {
        let appearance = store.settings.appearance
        let theme = TerminalTheme.resolve(appearance.theme)
        let style = TranscriptStyle(fontName: appearance.fontName, size: CGFloat(appearance.fontSize),
                                    ink: Color(nsColor: theme.foreground), paper: Color(nsColor: theme.background),
                                    accent: Color(nsColor: theme.cursor))
        let lastId = feed.entries.last?.id
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(feed.entries) { entry in
                    switch entry.kind {
                    case .prompt: PromptRow(text: entry.text, style: style)
                    case .text: MessageText(text: entry.text, style: style)
                    case .tools: ToolRun(entry: entry, live: entry.id == lastId && entry.pending, feed: feed, style: style)
                    }
                }
            }
            .padding(.leading, 16).padding(.trailing, 14).padding(.top, 34).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .background(style.paper)
        .overlay(alignment: .topTrailing) {
            Button(action: onDetailed) {
                Text("Detailed view").font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(style.paper))
                    .background(Capsule().fill(style.ink.opacity(0.08)))
                    .overlay(Capsule().stroke(style.ink.opacity(0.12)))
            }
            .buttonStyle(.plain).foregroundStyle(style.ink.opacity(0.65))
            .padding(.top, 6).padding(.trailing, 14)
            .help("Show the terminal as Claude Code prints it  ⇧⌘O")
        }
        .overlay(alignment: .bottom) { Rectangle().fill(style.ink.opacity(0.08)).frame(height: 1) }
    }
}

struct TranscriptStyle {
    var fontName: String
    var size: CGFloat
    var ink: Color
    var paper: Color
    var accent: Color

    func font(_ delta: CGFloat = 0, bold: Bool = false) -> Font {
        let f = Font.custom(fontName, size: size + delta)
        return bold ? f.weight(.semibold) : f
    }
    var soft: Color { ink.opacity(0.62) }
    var faint: Color { ink.opacity(0.42) }
    var fill: Color { ink.opacity(0.055) }
}

private struct PromptRow: View {
    var text: String
    var style: TranscriptStyle

    var body: some View {
        Text(text)
            .font(style.font())
            .foregroundStyle(style.paper)
            .lineSpacing(3)
            .textSelection(.enabled)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(style.ink.opacity(0.86)))
            .padding(.top, 6)
    }
}

/// What Claude said, with just enough Markdown to read well: headings, bullets, inline styles, code.
private struct MessageText: View {
    var text: String
    var style: TranscriptStyle

    private struct Block: Identifiable {
        let id: Int
        var text: AttributedString
        var code = false
        var heading = false
        var indent: CGFloat = 0
        var gap = false
    }

    private static func parse(_ source: String) -> [Block] {
        var blocks: [Block] = []
        var inCode = false, gap = false
        for raw in source.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); gap = true; continue }
            if inCode {
                blocks.append(Block(id: blocks.count, text: AttributedString(raw), code: true, gap: gap)); gap = false
                continue
            }
            if trimmed.isEmpty { gap = true; continue }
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
            if bullet { text = AttributedString("• ") + text }
            blocks.append(Block(id: blocks.count, text: text, heading: heading,
                                indent: CGFloat(min(leading, 8)) * 6 + (bullet ? 4 : 0), gap: gap && !blocks.isEmpty))
            gap = false
        }
        return blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Self.parse(text)) { block in
                Text(block.text)
                    .font(style.font(block.code ? -1 : 0, bold: block.heading))
                    .foregroundStyle(block.code ? style.soft : style.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, block.indent + (block.code ? 10 : 0))
                    .padding(.top, block.gap ? 8 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
    }
}

/// A run of tool calls. One call is just its row; several fold into a line that says what was done.
private struct ToolRun: View {
    /// How many rows a run shows while Claude is still working through it.
    private static let liveRows = 4
    var entry: TranscriptEntry
    var live: Bool
    var feed: TranscriptFeed
    var style: TranscriptStyle
    @State private var hovering = false

    var body: some View {
        if entry.calls.count == 1, let call = entry.calls.first {
            CallRow(call: call, feed: feed, style: style)
        } else {
            let userOpen = feed.openRuns.contains(entry.id)
            let open = userOpen || (live && !feed.closedRuns.contains(entry.id))
            let shown = userOpen ? entry.calls : Array(entry.calls.suffix(Self.liveRows))
            let allOpen = entry.calls.allSatisfy { feed.openCalls.contains($0.id) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Button { toggle(open) } label: {
                        HStack(spacing: 8) {
                            Chevron(open: open, style: style)
                            if live { Working(style: style) }
                            Text(live ? entry.doing : entry.summary).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 8)
                            Text(count).foregroundStyle(style.faint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if open, userOpen {
                        Button(allOpen ? "Close all" : "Open all") {
                            let ids = entry.calls.map(\.id)
                            if allOpen { feed.openCalls.subtract(ids) } else { feed.openCalls.formUnion(ids) }
                        }
                        .buttonStyle(.plain).foregroundStyle(style.accent)
                    }
                }
                .font(style.font(-1))
                .foregroundStyle(style.soft)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? style.fill : .clear))
                .onHover { hovering = $0 }
                if open {
                    VStack(alignment: .leading, spacing: 0) {
                        if shown.count < entry.calls.count {
                            Button("\(entry.calls.count - shown.count) earlier") { feed.openRuns.insert(entry.id) }
                                .buttonStyle(.plain).font(style.font(-2)).foregroundStyle(style.faint)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                        }
                        ForEach(shown) { CallRow(call: $0, feed: feed, style: style) }
                    }
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(style.ink.opacity(0.12)).frame(width: 1).padding(.leading, 11) }
                }
            }
        }
    }

    private var count: String {
        let n = entry.calls.count
        if live { return "\(n) steps so far" }
        return [("\(n) steps"), entry.duration].compactMap { $0 }.joined(separator: ", ")
    }

    private func toggle(_ open: Bool) {
        if open { feed.openRuns.remove(entry.id); feed.closedRuns.insert(entry.id) }
        else { feed.closedRuns.remove(entry.id); feed.openRuns.insert(entry.id) }
    }
}

/// One tool call. Closed it is a line; open it shows what the tool was given and what came back.
private struct CallRow: View {
    /// Lines of output an opened row starts with; "Show all" lifts the limit.
    private static let previewLines = 14
    var call: ToolCall
    var feed: TranscriptFeed
    var style: TranscriptStyle
    @State private var hovering = false

    var body: some View {
        let open = feed.openCalls.contains(call.id)
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if open { feed.openCalls.remove(call.id) } else { feed.openCalls.insert(call.id) }
            } label: {
                HStack(spacing: 8) {
                    Chevron(open: open, style: style)
                    Text(call.name).font(style.font(-1, bold: true)).foregroundStyle(style.ink).lineLimit(1).fixedSize()
                    Text(call.subject).foregroundStyle(style.soft).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    if call.pending { Working(style: style) }
                    Text(call.outcome).foregroundStyle(call.isError ? Color.red.opacity(0.8) : style.faint).lineLimit(1).fixedSize()
                }
                .font(style.font(-1))
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? style.fill : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            if open { detail }
        }
    }

    @ViewBuilder private var detail: some View {
        let full = feed.fullCalls.contains(call.id)
        let lines = (call.result ?? "").components(separatedBy: "\n")
        let clipped = !full && lines.count > Self.previewLines
        let output = clipped ? lines.prefix(Self.previewLines).joined(separator: "\n") : (call.result ?? "")
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.input(call, style: style))
                .font(style.font(-2)).lineSpacing(2).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if call.pending {
                Text("Still running").font(style.font(-2)).foregroundStyle(style.faint)
            } else if !output.isEmpty {
                Rectangle().fill(style.ink.opacity(0.08)).frame(height: 1)
                Text(output)
                    .font(style.font(-2)).foregroundStyle(style.soft).lineSpacing(2).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if clipped || full && lines.count > Self.previewLines {
                Button(full ? "Show less" : "Show all \(lines.count) lines") {
                    if full { feed.fullCalls.remove(call.id) } else { feed.fullCalls.insert(call.id) }
                }
                .buttonStyle(.plain).font(style.font(-2, bold: true)).foregroundStyle(style.accent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(style.fill))
        .padding(.leading, 22).padding(.bottom, 4)
    }

    /// The call's input, with an edit's removed and added lines in red and green.
    private static func input(_ call: ToolCall, style: TranscriptStyle) -> AttributedString {
        guard call.kind == .edit else {
            var s = AttributedString(call.input); s.foregroundColor = style.ink; return s
        }
        var out = AttributedString()
        for (i, line) in call.input.components(separatedBy: "\n").enumerated() {
            var s = AttributedString((i == 0 ? "" : "\n") + line)
            if i == 0 { s.foregroundColor = style.ink }
            else if line.hasPrefix("+") { s.foregroundColor = Color(nsColor: .systemGreen).opacity(0.95) }
            else if line.hasPrefix("-") { s.foregroundColor = Color(nsColor: .systemRed).opacity(0.9) }
            else { s.foregroundColor = style.soft }
            out += s
        }
        return out
    }
}

private struct Chevron: View {
    var open: Bool
    var style: TranscriptStyle
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(style.faint)
            .rotationEffect(.degrees(open ? 90 : 0))
            .frame(width: 10)
    }
}

/// The dot that says a call is in progress.
private struct Working: View {
    var style: TranscriptStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    var body: some View {
        Circle().fill(style.accent).frame(width: 7, height: 7)
            .opacity(dim ? 0.25 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dim = true }
            }
    }
}
