import AppKit
import SwiftUI

/// The conversation drawn for reading: what was asked, what Claude said, and each run of tool calls
/// folded into one line that opens into a list, each row of which opens into its full output.
struct SimpleTranscriptView: View {
    var feed: TranscriptFeed
    var onDetailed: () -> Void
    /// Called when a key is pressed while the conversation has the keyboard: give it to the terminal.
    var onType: () -> Void
    private var store = SettingsStore.shared

    init(feed: TranscriptFeed, onDetailed: @escaping () -> Void, onType: @escaping () -> Void = {}) {
        self.feed = feed
        self.onDetailed = onDetailed
        self.onType = onType
    }

    private static let bottom = "transcript-bottom"
    /// Whether the view is following the end of the conversation. Not view state: changing it redraws nothing.
    @State private var pin = Pin()
    private final class Pin { var on = true; var jumping = false }
    private struct ScrollMetrics: Equatable { var content, container, offset, inset: CGFloat }
    /// Where the drawn part of the conversation starts. Every row drawn is measured, so the height of
    /// the whole is exact and the end is a place the view can go to and stay at. Drawing rows only as
    /// they scroll into view left the height a guess: the view went blank, stopped short of the end,
    /// or bounced. A long conversation therefore opens on its latest part, with the rest one click away.
    @State private var first: Int?
    private static let page = 30

    var body: some View {
        let appearance = store.settings.appearance
        let theme = TerminalTheme.resolve(appearance.theme)
        let style = TranscriptStyle(fontName: appearance.fontName, size: CGFloat(appearance.fontSize),
                                    ink: Color(nsColor: theme.foreground), paper: Color(nsColor: theme.background),
                                    accent: Color(nsColor: theme.cursor))
        let lastId = feed.entries.last?.id
        let waiting = feed.queued.filter { !$0.text.hasPrefix("<") }
        // Goes up by one each time something is sent, and stays put when a queued message is taken up.
        let sent = feed.entries.reduce(0) { $1.kind == .prompt ? $0 + 1 : $0 } + waiting.count
        let count = feed.entries.count
        let start = min(first ?? max(0, count - Self.page), count)
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if start > 0 {
                    Button { first = max(0, start - Self.page) } label: {
                        Text("Show earlier messages").font(style.prose(-2)).foregroundStyle(style.soft)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule().fill(style.fill))
                    }
                    .buttonStyle(.plain).pointerStyle(.link)
                    .frame(maxWidth: .infinity)
                }
                ForEach(feed.entries[start...]) { entry in
                    switch entry.kind {
                    case .prompt: PromptRow(text: entry.text, style: style)
                    case .text: MessageText(text: entry.text, style: style, onType: onType)
                    case .tools: ToolRun(entry: entry, live: entry.id == lastId && entry.pending, feed: feed, style: style)
                    }
                }
                // Sent while Claude was busy: not part of the conversation yet, but on its way.
                ForEach(waiting) { entry in
                    PromptRow(text: entry.text, style: style, queued: true)
                }
                Color.clear.frame(height: 1).id(Self.bottom)
            }
            .padding(.leading, 16).padding(.trailing, 14).padding(.top, 34).padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        // Fix the start once the conversation is known, so rows are only ever added while it is read.
        .onChange(of: count, initial: true) { old, new in
            if new == 0 { first = nil }
            else if first == nil || new < old { first = max(0, new - Self.page) }
        }
        // Sending a message always brings the end back into view, however far up the reader had scrolled.
        .onChange(of: sent) { old, new in
            guard new > old else { return }
            pin.on = true
            DispatchQueue.main.async { proxy.scrollTo(Self.bottom, anchor: .bottom) }
        }
        // Stay at the end while it is where the reader is: when the conversation grows, or the view is
        // resized as Claude's own rows under it come and go, follow it. Only the reader scrolling away
        // (the offset moving with nothing else changing) lets go, and scrolling back down takes hold again.
        .onScrollGeometryChange(for: ScrollMetrics.self) { g in
            ScrollMetrics(content: g.contentSize.height, container: g.containerSize.height,
                          offset: g.contentOffset.y, inset: g.contentInsets.bottom)
        } action: { old, new in
            let gap = new.content + new.inset - new.offset - new.container
            if new.content != old.content || new.container != old.container {
                // Rows are measured as they come into view, so a jump to the end can itself change the
                // height. Jump only when the end is out of reach, and once per pass, so it settles.
                guard pin.on, gap > 1, !pin.jumping else { return }
                pin.jumping = true
                DispatchQueue.main.async {
                    pin.jumping = false
                    proxy.scrollTo(Self.bottom, anchor: .bottom)
                }
            } else if !pin.jumping {
                pin.on = gap < 60
            }
        }
        }
        .background(style.paper)
        .overlay(alignment: .topTrailing) {
            Button(action: onDetailed) {
                Text("Detailed view").font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Capsule().fill(style.paper))
                    .background(Capsule().fill(style.ink.opacity(0.08)))
                    .overlay(Capsule().stroke(style.ink.opacity(0.12)))
            }
            .buttonStyle(.plain).pointerStyle(.link).foregroundStyle(style.ink.opacity(0.65))
            .padding(.top, 6).padding(.trailing, 14)
            .help("Show the terminal as Claude Code prints it  ⇧⌘O")
        }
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
    /// The reading font: what Claude says and what was asked. Code and tool output keep `font`.
    func prose(_ delta: CGFloat = 0, bold: Bool = false) -> Font {
        .system(size: size + delta, weight: bold ? .semibold : .regular)
    }
    var soft: Color { ink.opacity(0.62) }
    var faint: Color { ink.opacity(0.42) }
    var fill: Color { ink.opacity(0.055) }
}

private struct PromptRow: View {
    var text: String
    var style: TranscriptStyle
    var queued = false
    /// A pasted log or another session's report can run to megabytes, and every row is drawn whole:
    /// show the start of a long message until the rest is asked for.
    @State private var whole = false
    private static let limit = 1500

    var body: some View {
        let long = text.utf16.count > Self.limit
        VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(long && !whole ? String(text.prefix(Self.limit)) + "…" : text)
                .font(style.prose())
                .foregroundStyle(queued ? style.soft : style.ink)
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if queued {
                Text("queued").font(style.prose(-3)).foregroundStyle(style.faint).fixedSize()
            }
        }
        if long {
            Button(whole ? "Show less" : "Show all") { whole.toggle() }
                .buttonStyle(.plain).pointerStyle(.link)
                .font(style.prose(-2)).foregroundStyle(style.soft)
        }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(style.ink.opacity(queued ? 0.035 : 0.07)))
        .padding(.top, 6)
    }
}

/// What Claude said, as one piece of text so a drag can select across paragraphs, lists, code and
/// tables alike. Just enough Markdown to read well: headings, lists, tables, inline styles, code.
private struct MessageText: NSViewRepresentable {
    var text: String
    var style: TranscriptStyle
    var onType: () -> Void

    final class Coordinator { var key = "" }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReadingTextView {
        let view = ReadingTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 2
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: ReadingTextView, context: Context) {
        view.onType = onType
        let key = "\(style.fontName)|\(style.size)|\(style.ink)|\(text)"
        guard key != context.coordinator.key else { return }
        context.coordinator.key = key
        view.textStorage?.setAttributedString(MessageMarkdown.render(text, style: style))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReadingTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = nsView.textContainer, let layout = nsView.layoutManager else { return nil }
        if abs(container.size.width - width) > 0.5 {
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }
}

/// A read-only text view that hands typing back to the terminal, so clicking in the conversation to
/// select something never leaves the keyboard pointing at nothing.
final class ReadingTextView: NSTextView {
    var onType: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.command), let onType else { return super.keyDown(with: event) }
        onType()
        if let window, window.firstResponder !== self { window.sendEvent(event) }
    }
}

/// Turns a message's Markdown into styled text.
private enum MessageMarkdown {
    private enum Kind {
        case text(String, heading: Int, marker: String?, indent: CGFloat)
        case code(String)
        case table([[String]])
    }
    private struct Block {
        var kind: Kind
        var gap = false
    }

    /// The cells of one `| a | b |` line.
    private static func cells(_ line: String) -> [String] {
        var body = line.replacingOccurrences(of: "\\|", with: "\u{1}")
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.components(separatedBy: "|").map {
            $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces)
        }
    }

    /// The `|---|:--:|` line that makes the line above it a table header.
    private static func isRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("|") && t.contains("-") && t.allSatisfy { "|-: ".contains($0) }
    }

    private static func parse(_ source: String) -> [Block] {
        var blocks: [Block] = []
        var inCode = false, gap = false
        let lines = source.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let raw = lines[i]
            i += 1
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); gap = true; continue }
            if inCode {
                if !gap, let last = blocks.indices.last, case .code(let sofar) = blocks[last].kind {
                    blocks[last].kind = .code(sofar + "\n" + raw)
                } else {
                    blocks.append(Block(kind: .code(raw), gap: true)); gap = false
                }
                continue
            }
            if trimmed.isEmpty { gap = true; continue }

            if trimmed.hasPrefix("|"), i < lines.count, isRule(lines[i]) {
                var rows = [cells(trimmed)]
                i += 1
                while i < lines.count {
                    let next = lines[i].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix("|") else { break }
                    rows.append(cells(next))
                    i += 1
                }
                let width = rows[0].count
                rows = rows.map { Array(($0 + Array(repeating: "", count: width)).prefix(width)) }
                blocks.append(Block(kind: .table(rows), gap: true))
                gap = true
                continue
            }

            var line = trimmed
            var heading = 0
            let hashes = line.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
                line = String(line.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)
                heading = hashes
            }
            let leading = raw.prefix { $0 == " " }.count
            var marker: String?
            let digits = line.prefix { $0.isNumber }
            let afterDigits = line.dropFirst(digits.count)
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                line = String(line.dropFirst(2)); marker = "•"
            } else if (1...3).contains(digits.count), afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ") {
                line = String(afterDigits.dropFirst(2)); marker = "\(digits)."
            }
            blocks.append(Block(kind: .text(line, heading: heading, marker: marker,
                                            indent: CGFloat(min(leading, 8)) * 6 + (marker == nil ? 0 : 4)),
                                gap: gap))
            gap = false
        }
        return blocks
    }

    /// How much bigger than body text a heading of this level is.
    private static func lift(_ level: Int) -> CGFloat {
        switch level {
        case 1: 5
        case 2: 3
        case 3: 1
        default: 0
        }
    }

    /// Bold, italic, inline code, strikethrough and links inside one line.
    private static func inline(_ source: String, font base: NSFont, mono: NSFont, color: NSColor) -> NSAttributedString {
        let parsed = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var font = base
            if intent.contains(.code) {
                font = NSFont(descriptor: mono.fontDescriptor, size: max(8, base.pointSize - 1)) ?? mono
            } else {
                var traits = base.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                if traits != base.fontDescriptor.symbolicTraits {
                    font = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: base.pointSize) ?? base
                }
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return out
    }

    static func render(_ source: String, style: TranscriptStyle) -> NSAttributedString {
        let size = style.size
        let ink = NSColor(style.ink)
        let soft = ink.withAlphaComponent(0.62)
        let body = NSFont.systemFont(ofSize: size)
        let mono = NSFont(name: style.fontName, size: size - 1) ?? .monospacedSystemFont(ofSize: size - 1, weight: .regular)
        let out = NSMutableAttributedString()

        // Each piece is one paragraph. The line break that ends it carries its own styling, which is
        // what makes the paragraph (or table cell) it closes keep its shape.
        func add(_ piece: NSAttributedString, _ paragraph: NSParagraphStyle) {
            if out.length > 0 {
                out.append(NSAttributedString(string: "\n", attributes: out.attributes(at: out.length - 1, effectiveRange: nil)))
            }
            let m = NSMutableAttributedString(attributedString: piece.length == 0 ? NSAttributedString(string: " ", attributes: [.font: body]) : piece)
            m.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: m.length))
            out.append(m)
        }
        func paragraph(before: CGFloat, first: CGFloat = 0, rest: CGFloat = 0, line: CGFloat = 4) -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = out.length == 0 ? 0 : before
            p.firstLineHeadIndent = first
            p.headIndent = rest
            p.lineSpacing = line
            return p
        }
        /// A sliver of space, so a table does not sit flush against the text around it.
        func spacer() {
            add(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)]), NSParagraphStyle.default)
        }

        for block in parse(source) {
            switch block.kind {
            case .text(let line, let heading, let marker, let indent):
                let font = heading > 0 ? NSFont.systemFont(ofSize: size + lift(heading), weight: .semibold) : body
                let content = inline(line, font: font, mono: mono, color: ink)
                var before: CGFloat = block.gap ? 10 : 3
                if heading > 0, block.gap { before += 5 }
                guard let marker else {
                    add(content, paragraph(before: before, first: indent, rest: indent))
                    continue
                }
                let markerFont = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
                let hang = indent + ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width) + 8
                let p = paragraph(before: before, first: indent, rest: hang)
                p.tabStops = [NSTextTab(textAlignment: .left, location: hang)]
                let item = NSMutableAttributedString(string: marker + "\t", attributes: [.font: markerFont, .foregroundColor: soft])
                item.append(content)
                add(item, p)

            case .code(let code):
                for (n, line) in code.components(separatedBy: "\n").enumerated() {
                    add(NSAttributedString(string: line.isEmpty ? " " : line, attributes: [.font: mono, .foregroundColor: soft]),
                        paragraph(before: n == 0 ? 10 : 0, first: 10, rest: 10, line: 3))
                }

            case .table(let rows):
                if out.length > 0 { spacer() }
                let table = NSTextTable()
                table.numberOfColumns = rows[0].count
                table.collapsesBorders = true
                let cellFont = NSFont.systemFont(ofSize: size - 1)
                let headFont = NSFont.systemFont(ofSize: size - 1, weight: .semibold)
                for (r, row) in rows.enumerated() {
                    for (c, cell) in row.enumerated() {
                        let box = NSTextTableBlock(table: table, startingRow: r, rowSpan: 1, startingColumn: c, columnSpan: 1)
                        box.setWidth(1, type: .absoluteValueType, for: .border)
                        box.setWidth(7, type: .absoluteValueType, for: .padding)
                        box.setBorderColor(ink.withAlphaComponent(0.18))
                        if r == 0 { box.backgroundColor = ink.withAlphaComponent(0.055) }
                        let p = NSMutableParagraphStyle()
                        p.textBlocks = [box]
                        p.lineSpacing = 3
                        add(inline(cell, font: r == 0 ? headFont : cellFont, mono: mono, color: ink), p)
                    }
                }
                spacer()
            }
        }
        return out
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
            // Open unless closed by hand. A run still in progress shows only its latest rows.
            let open = !feed.closedRuns.contains(entry.id)
            let shown = userOpen || !live ? entry.calls : Array(entry.calls.suffix(Self.liveRows))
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
                    .buttonStyle(.plain).pointerStyle(.link)
                    if open, shown.count == entry.calls.count {
                        Button(allOpen ? "Close all" : "Open all") {
                            let ids = entry.calls.map(\.id)
                            if allOpen { feed.openCalls.subtract(ids) } else { feed.openCalls.formUnion(ids) }
                        }
                        .buttonStyle(.plain).pointerStyle(.link).foregroundStyle(style.accent)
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
                                .buttonStyle(.plain).pointerStyle(.link).font(style.font(-2)).foregroundStyle(style.faint)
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
            .buttonStyle(.plain).pointerStyle(.link)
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
                .buttonStyle(.plain).pointerStyle(.link).font(style.font(-2, bold: true)).foregroundStyle(style.accent)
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
