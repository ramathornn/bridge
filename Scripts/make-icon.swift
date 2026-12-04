import AppKit

// Usage: swift make-icon.swift <output.iconset dir>
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func render(_ px: Int) -> NSImage {
    let size = CGFloat(px)
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    let inset = size * 0.08
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let path = NSBezierPath(roundedRect: rect, xRadius: size * 0.2, yRadius: size * 0.2)
    let gradient = NSGradient(colors: [NSColor(srgbRed: 0.11, green: 0.16, blue: 0.27, alpha: 1),
                                       NSColor(srgbRed: 0.04, green: 0.07, blue: 0.13, alpha: 1)])!
    gradient.draw(in: path, angle: -90)
    // subtle top highlight
    NSColor.white.withAlphaComponent(0.08).setStroke()
    path.lineWidth = max(1, size * 0.01)
    path.stroke()
    // prompt glyph
    let font = NSFont(name: "Menlo-Bold", size: size * 0.46) ?? NSFont.monospacedSystemFont(ofSize: size * 0.46, weight: .bold)
    let chevron = NSAttributedString(string: "❯", attributes: [.font: font, .foregroundColor: NSColor.white])
    let cs = chevron.size()
    chevron.draw(at: NSPoint(x: size * 0.24, y: (size - cs.height) / 2 + size * 0.02))
    // cursor block
    let cursor = NSRect(x: size * 0.56, y: size * 0.32, width: size * 0.17, height: size * 0.36)
    NSColor(srgbRed: 0.30, green: 0.64, blue: 1.0, alpha: 1).setFill()
    NSBezierPath(roundedRect: cursor, xRadius: size * 0.02, yRadius: size * 0.02).fill()
    img.unlockFocus()
    return img
}

func save(_ img: NSImage, _ name: String) {
    guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return }
    try? png.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
}

for base in [16, 32, 128, 256, 512] {
    save(render(base), "icon_\(base)x\(base).png")
    save(render(base * 2), "icon_\(base)x\(base)@2x.png")
}
print("iconset written to \(out)")
