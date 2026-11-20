// Renders Omi's icon (sunrise gradient squircle + three white bars) to PNG.
// Usage: swift Tools/icon/make-icon.swift <size> <out.png>
import AppKit
let size = CGFloat(Double(CommandLine.arguments[1]) ?? 128)
let out = CommandLine.arguments[2]
let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
    let path = NSBezierPath(roundedRect: r.insetBy(dx: size * 0.04, dy: size * 0.04), xRadius: size * 0.23, yRadius: size * 0.23)
    NSGradient(colors: [NSColor(srgbRed: 0.976, green: 0.451, blue: 0.047, alpha: 1),
                        NSColor(srgbRed: 1.0, green: 0.690, blue: 0.325, alpha: 1),
                        NSColor(srgbRed: 0.647, green: 0.733, blue: 0.988, alpha: 1)])!.draw(in: path, angle: -50)
    NSColor.white.setFill()
    let w = size * 0.11, gap = size * 0.08, hs = [size * 0.22, size * 0.44, size * 0.22]
    var x = (size - (w * 3 + gap * 2)) / 2
    for h in hs { NSBezierPath(roundedRect: NSRect(x: x, y: (size - h) / 2, width: w, height: h), xRadius: w / 2, yRadius: w / 2).fill(); x += w + gap }
    return true
}
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
