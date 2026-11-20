import CoreGraphics
import Foundation

/// Coordinate conversions between the spaces the agent deals with. All screen values are global points with a
/// top-left origin (the space of AX frames and CGEvent locations).
public enum Geometry {
    /// Browser viewport metrics reported by the content script (CSS px; 1 CSS px = 1 point at 100% zoom).
    public struct Viewport: Sendable, Equatable, Codable {
        public var screenX: Double
        public var screenY: Double
        public var outerWidth: Double
        public var outerHeight: Double
        public var innerWidth: Double
        public var innerHeight: Double

        public init(screenX: Double, screenY: Double, outerWidth: Double, outerHeight: Double, innerWidth: Double, innerHeight: Double) {
            self.screenX = screenX
            self.screenY = screenY
            self.outerWidth = outerWidth
            self.outerHeight = outerHeight
            self.innerWidth = innerWidth
            self.innerHeight = innerHeight
        }

        /// Top-left of the page viewport on screen: Chrome's toolbar sits above it, no side or bottom chrome.
        public var origin: CGPoint {
            CGPoint(x: screenX + max(0, outerWidth - innerWidth), y: screenY + max(0, outerHeight - innerHeight))
        }

        public var frame: CGRect { CGRect(origin: origin, size: CGSize(width: innerWidth, height: innerHeight)) }
    }

    /// A DOM client rect (viewport CSS px) → screen points.
    public static func screenRect(client: CGRect, viewport: Viewport) -> CGRect {
        client.offsetBy(dx: viewport.origin.x, dy: viewport.origin.y)
    }

    /// Normalized 0...1000 coordinates (vision `click_point`, Gemini computer use) inside `frame` → screen point.
    /// Values are clamped to the frame so a sloppy 1000 never lands outside the window.
    public static func screenPoint(normalizedX x: Double, y: Double, in frame: CGRect) -> CGPoint {
        let nx = min(max(x, 0), 999.999) / 1000, ny = min(max(y, 0), 999.999) / 1000
        return CGPoint(x: frame.minX + nx * frame.width, y: frame.minY + ny * frame.height)
    }

    /// Screen point → normalized 0...1000 inside `frame`.
    public static func normalized(_ p: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: (p.x - frame.minX) / frame.width * 1000, y: (p.y - frame.minY) / frame.height * 1000)
    }

    /// A screen rect → pixel rect inside a screenshot of `windowFrame` that is `pixelSize` big (Set-of-Marks boxes).
    public static func pixelRect(screen rect: CGRect, windowFrame: CGRect, pixelSize: CGSize) -> CGRect {
        let sx = pixelSize.width / windowFrame.width, sy = pixelSize.height / windowFrame.height
        return CGRect(x: (rect.minX - windowFrame.minX) * sx, y: (rect.minY - windowFrame.minY) * sy,
                      width: rect.width * sx, height: rect.height * sy)
    }

    /// A pixel point in a screenshot → screen point.
    public static func screenPoint(pixel p: CGPoint, windowFrame: CGRect, pixelSize: CGSize) -> CGPoint {
        CGPoint(x: windowFrame.minX + p.x / pixelSize.width * windowFrame.width,
                y: windowFrame.minY + p.y / pixelSize.height * windowFrame.height)
    }

    /// Scales `size` down so its longest side is at most `maxSide` (never up).
    public static func fit(_ size: CGSize, maxSide: Double) -> CGSize {
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return size }
        let s = maxSide / longest
        return CGSize(width: (size.width * s).rounded(), height: (size.height * s).rounded())
    }

    /// Center of a rect.
    public static func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
}
