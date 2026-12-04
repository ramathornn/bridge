import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The switch for the phone page, with what to open and the pairing code while it is on.
struct RemotePanel: View {
    var server = RemoteServer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(get: { server.isOn }, set: { $0 ? server.start() : server.stop() })) {
                Text("Remote").font(.system(size: 13, weight: .semibold))
            }
            .toggleStyle(.switch)

            if let problem = server.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            if server.isOn, let link = server.link, let plain = server.plainLink {
                if let qr = Self.qr(link) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 168, height: 168)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("QR code for the remote page")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open on your phone").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(plain).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pairing code, asked once per phone").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(server.code).font(.system(size: 20, weight: .medium, design: .monospaced)).textSelection(.enabled)
                }
                HStack {
                    Button("Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(plain, forType: .string)
                    }
                    Button("Forget Phones") { server.unpairAll() }
                        .help("Every phone has to enter the pairing code again")
                }
                .controlSize(.small)
            } else {
                Text("See every tab from your phone, read what each one said and send it messages.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Text("Local network only. Off again when Bridge quits.")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(width: 240, alignment: .leading)
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Shows the same panel in its own small window (the menu's way in).
@MainActor
enum RemoteWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: RemotePanel()))
            w.title = "Remote"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
    }
}
