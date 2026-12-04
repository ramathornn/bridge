import AppKit

/// Optional multi-line composer under the terminal. Return sends, Shift+Return inserts a newline, Esc closes.
final class RichInputView: NSView, NSTextViewDelegate {
    var onSend: ((String) -> Void)?
    var onDismiss: (() -> Void)?
    private var lastEscape = Date.distantPast
    var maxLines = 8 { didSet { invalidateIntrinsicContentSize() } }

    let textView = NSTextView()
    private let scroll = NSScrollView()
    private let placeholder = NSTextField(labelWithString: "Message… ↩ send · ⇧↩ newline · esc close")
    private let border = NSView()
    private var heightConstraint: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        border.wantsLayer = true
        border.layer?.backgroundColor = NSColor.separatorColor.cgColor
        border.translatesAutoresizingMaskIntoConstraints = false
        addSubview(border)

        textView.delegate = self
        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        placeholder.font = NSFont.systemFont(ofSize: 12)
        placeholder.textColor = .tertiaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)

        heightConstraint = heightAnchor.constraint(equalToConstant: 44)
        NSLayoutConstraint.activate([
            border.topAnchor.constraint(equalTo: topAnchor),
            border.leadingAnchor.constraint(equalTo: leadingAnchor),
            border.trailingAnchor.constraint(equalTo: trailingAnchor),
            border.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: border.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            placeholder.topAnchor.constraint(equalTo: border.bottomAnchor, constant: 9),
            heightConstraint,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func focusEditor() { window?.makeFirstResponder(textView) }

    private func updateHeight() {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc).height
        let lineH = (textView.font?.boundingRectForFont.height ?? 16)
        let maxH = lineH * CGFloat(maxLines) + 16
        heightConstraint.constant = min(max(used + 16 + 1, 44), maxH)
        placeholder.isHidden = !textView.string.isEmpty
    }

    func textDidChange(_ notification: Notification) { updateHeight() }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            let text = textView.string.trimmingCharacters(in: .newlines)
            guard !text.isEmpty else { return true }
            onSend?(text)
            textView.string = ""
            updateHeight()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            // Esc on an empty composer hides it. With text, two Escs within half a second clear it.
            if textView.string.isEmpty { onDismiss?(); return true }
            let now = Date()
            if now.timeIntervalSince(lastEscape) < 0.5 {
                textView.string = ""
                updateHeight()
                lastEscape = .distantPast
            } else {
                lastEscape = now
            }
            return true
        default:
            return false
        }
    }
}
