import AppKit
import ApplicationServices
import OmiUI
import SwiftUI

/// Small non-activating panel placed just above the text caret of the focused app (Step 4.5).
@MainActor
final class CapsuleController {
    let model = CapsuleModel()
    private let panel: NSPanel
    private let host: NSHostingView<CapsuleView>

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        host = NSHostingView(rootView: CapsuleView(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
    }

    var isVisible: Bool { panel.isVisible }

    func show() {
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let anchor = Self.caretRect() ?? Self.fallbackRect()
        // AppKit coords: bottom-left origin. Place the capsule above the caret, clamped to the screen.
        let screen = NSScreen.screens.first { $0.frame.contains(anchor.origin) } ?? NSScreen.main
        var origin = NSPoint(x: anchor.minX - 26, y: anchor.maxY + 2)
        if let vf = screen?.visibleFrame {
            origin.x = min(max(origin.x, vf.minX), vf.maxX - size.width)
            origin.y = min(max(origin.y, vf.minY), vf.maxY - size.height)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }

    func hide(after delay: TimeInterval = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [panel] in panel.orderOut(nil) }
    }

    /// Caret bounds via Accessibility, converted to AppKit screen coordinates.
    static func caretRect() -> NSRect? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        let el = unsafeBitCast(f, to: AXUIElement.self)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success, let range = rangeRef else {
            return elementFrame(el)
        }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, range, &boundsRef) == .success,
              let b = boundsRef, CFGetTypeID(b) == AXValueGetTypeID() else { return elementFrame(el) }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(b, to: AXValue.self), .cgRect, &rect), rect.width >= 0, rect.height > 0 else { return elementFrame(el) }
        return flip(rect)
    }

    private static func elementFrame(_ el: AXUIElement) -> NSRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = posRef, let s = sizeRef else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &pos)
        AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &size)
        return flip(CGRect(x: pos.x, y: pos.y, width: 1, height: min(size.height, 24)))
    }

    /// AX uses top-left origin of the primary screen; AppKit uses bottom-left.
    private static func flip(_ r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    private static func fallbackRect() -> NSRect {
        let m = NSEvent.mouseLocation
        return NSRect(x: m.x, y: m.y, width: 1, height: 1)
    }
}
