import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Window capture with ScreenCaptureKit (Step 1c). Needs Screen Recording permission: check `hasPermission`, ask once
/// with `requestPermission()` (macOS shows its own prompt and Omi must be relaunched after the owner allows it).
public enum ScreenCapture {
    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt the first time; later calls just return the current state.
    @discardableResult
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// Captures the frontmost on-screen window of `pid` (or the one matching `frame`), scaled so its longest side is at
    /// most `maxSide` pixels. Returns the image and the window frame in screen points.
    public static func captureWindow(pid: pid_t, near frame: CGRect? = nil, maxSide: Double = 1280) async throws -> (CGImage, CGRect) {
        guard hasPermission else { throw ComputerError.permission("Screen Recording") }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 80 && $0.frame.height > 60 }
        let window: SCWindow?
        if let frame {
            window = candidates.min { distance($0.frame, frame) < distance($1.frame, frame) }
        } else {
            window = candidates.first   // SCShareableContent lists windows front to back
        }
        guard let window else { throw ComputerError.noWindow("That app") }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let size = Geometry.fit(window.frame.size, maxSide: maxSide)
        cfg.width = Int(size.width)
        cfg.height = Int(size.height)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        return (image, window.frame)
    }

    static func distance(_ a: CGRect, _ b: CGRect) -> Double {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    public static func jpeg(_ image: CGImage, quality: Double = 0.72) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    public static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}

/// Set-of-Marks overlay (Step 1c): numbered boxes over interactive elements, or a coordinate grid when there are none.
public enum SetOfMarks {
    public struct Mark: Sendable, Equatable {
        public var id: String           // "m3"
        public var element: UIElement   // the element it boxes (original id)
        public var pixelRect: CGRect
    }

    /// Picks marks: visible, reasonably sized interactive elements inside the window, at most `limit`, in reading order.
    public static func marks(for elements: [UIElement], windowFrame: CGRect, pixelSize: CGSize, limit: Int = 90) -> [Mark] {
        var out: [Mark] = []
        let interactive: Set<String> = ["button", "link", "textbox", "textarea", "checkbox", "radio", "combobox", "listbox", "option",
                                        "menuitem", "tab", "slider", "switch", "row", "cell", "image"]
        for e in elements.sorted(by: { $0.order < $1.order }) {
            guard out.count < limit, interactive.contains(e.role), let f = e.frame, f.width >= 4, f.height >= 4 else { continue }
            let visible = f.intersection(windowFrame)
            guard !visible.isNull, visible.width * visible.height >= 0.5 * f.width * f.height else { continue }
            let px = Geometry.pixelRect(screen: visible, windowFrame: windowFrame, pixelSize: pixelSize)
            out.append(Mark(id: "m\(out.count + 1)", element: e, pixelRect: px))
        }
        return out
    }

    static let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.90, 0.10, 0.20), (0.05, 0.45, 0.95), (0.05, 0.60, 0.25), (0.85, 0.40, 0.0),
                                                         (0.55, 0.15, 0.80), (0.0, 0.55, 0.60)]

    /// Draws marks (or a grid when `marks` is empty) onto a copy of `image`.
    public static func draw(_ image: CGImage, marks: [Mark], grid: Bool) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Work in a top-left coordinate space like the pixel rects.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        if grid {
            ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 0.4, alpha: 0.35))
            ctx.setLineWidth(1)
            for i in 1..<10 {
                let x = CGFloat(w) * CGFloat(i) / 10, y = CGFloat(h) * CGFloat(i) / 10
                ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x, y: CGFloat(h)))
                ctx.move(to: CGPoint(x: 0, y: y)); ctx.addLine(to: CGPoint(x: CGFloat(w), y: y))
                ctx.strokePath()
                label(ctx, "\(i * 100)", at: CGPoint(x: x + 2, y: 2), color: (0.9, 0, 0.4), size: 11)
                label(ctx, "\(i * 100)", at: CGPoint(x: 2, y: y + 2), color: (0.9, 0, 0.4), size: 11)
            }
        }
        for (i, m) in marks.enumerated() {
            let c = palette[i % palette.count]
            ctx.setStrokeColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 0.95))
            ctx.setLineWidth(2)
            ctx.stroke(m.pixelRect.insetBy(dx: -1, dy: -1))
            label(ctx, String(m.id.dropFirst()), at: CGPoint(x: max(0, m.pixelRect.minX - 1), y: max(0, m.pixelRect.minY - 15)), color: c, size: 12)
        }
        return ctx.makeImage()
    }

    /// A filled tag with white text; `p` is the tag's top-left in top-left coordinates.
    static func label(_ ctx: CGContext, _ text: String, at p: CGPoint, color: (CGFloat, CGFloat, CGFloat), size: CGFloat) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: CGColor(red: 1, green: 1, blue: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let bounds = CTLineGetImageBounds(line, ctx)
        let box = CGRect(x: p.x, y: p.y, width: bounds.width + 6, height: size + 3)
        ctx.setFillColor(CGColor(red: color.0, green: color.1, blue: color.2, alpha: 0.92))
        ctx.fill(box)
        ctx.saveGState()
        // Text draws upright in a bottom-left space: flip locally around the tag.
        ctx.translateBy(x: box.minX + 3, y: box.maxY - 3)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// Builds a vision observation: screenshot of the target window + marks from the last DOM/AX elements.
public enum VisionPerceiver {
    public static func perceive(_ target: TargetApp, base: Observation?, maxSide: Double = 1280) async throws -> Observation {
        let t0 = ContinuousClock.now
        let (image, frame) = try await ScreenCapture.captureWindow(pid: target.pid, near: base?.windowFrame, maxSide: maxSide)
        let px = CGSize(width: image.width, height: image.height)
        let marks = SetOfMarks.marks(for: base?.elements ?? [], windowFrame: frame, pixelSize: px)
        let drawn = SetOfMarks.draw(image, marks: marks, grid: marks.count < 3) ?? image
        guard let jpeg = ScreenCapture.jpeg(drawn) else { throw ComputerError.unsupported("Couldn't encode the screenshot.") }
        var markMap: [String: UIElement] = [:]
        var listed: [UIElement] = []
        for m in marks {
            markMap[m.id] = m.element
            var e = m.element
            e.id = m.id
            listed.append(e)
        }
        var obs = Observation(layer: .vision, app: target.name, bundleID: target.bundleID, pid: target.pid,
                              windowTitle: base?.windowTitle, url: base?.url, windowFrame: frame, elements: listed,
                              texts: Array((base?.texts ?? []).prefix(40)),
                              screenshot: Screenshot(data: jpeg, mimeType: "image/jpeg", pixelSize: px, frame: frame), marks: markMap)
        obs.perceiveMs = Int((ContinuousClock.now - t0).milliseconds)
        return obs
    }
}
