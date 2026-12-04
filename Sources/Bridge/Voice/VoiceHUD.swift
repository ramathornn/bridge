import AppKit
import SwiftUI
import Observation

@MainActor
@Observable
final class VoiceHUDModel {
    enum State: Equatable { case starting, listening, finishing, error(String) }
    var state: State = .starting
    var finalText = ""
    var volatileText = ""
    var keyName = "Fn"
}

@MainActor
final class VoiceHUDController {
    let model = VoiceHUDModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(over window: NSWindow) {
        hideWork?.cancel()
        model.finalText = ""; model.volatileText = ""
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let w: CGFloat = min(520, max(320, window.frame.width - 80))
        let x = window.frame.midX - w / 2
        let y = window.frame.minY + 28
        panel.setFrame(NSRect(x: x, y: y, width: w, height: 110), display: true)
        panel.orderFront(nil)
    }

    func hide(after delay: TimeInterval) {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 110),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: VoiceHUDView(model: model))
        return p
    }
}

struct VoiceHUDView: View {
    var model: VoiceHUDModel
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .scaleEffect(model.state == .listening && pulse ? 1.15 : 1)
                    .animation(model.state == .listening ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : .default, value: pulse)
                Text(headline).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("release \(model.keyName) to insert").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            if case .error(let msg) = model.state {
                Text(msg).font(.system(size: 12)).foregroundStyle(.primary).lineLimit(3)
            } else {
                (Text(model.finalText).foregroundStyle(.primary) +
                 Text(model.finalText.isEmpty || model.volatileText.isEmpty ? "" : " ") +
                 Text(model.volatileText).foregroundStyle(.secondary))
                    .font(.system(size: 13))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: 36, alignment: .topLeading)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.primary.opacity(0.08)))
        .padding(6)
        .onAppear { pulse = true }
    }

    private var icon: String {
        switch model.state {
        case .starting: return "mic"
        case .listening: return "mic.fill"
        case .finishing: return "text.insert"
        case .error: return "exclamationmark.triangle.fill"
        }
    }
    private var iconColor: Color {
        switch model.state {
        case .listening: return .red
        case .error: return .orange
        default: return .secondary
        }
    }
    private var headline: String {
        switch model.state {
        case .starting: return "Starting microphone…"
        case .listening: return "Listening"
        case .finishing: return "Inserting…"
        case .error: return "Dictation problem"
        }
    }
}
