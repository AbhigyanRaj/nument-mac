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
        // Next to the text cursor when the app reports it precisely; otherwise bottom-centre of the screen
        // (Terminal, Electron apps and others don't expose a caret, and a guessed spot looks random).
        if let caret = Self.caretRect(), let screen = NSScreen.screens.first(where: { $0.frame.contains(caret.origin) }) {
            model.docked = false
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            let vf = screen.visibleFrame
            var origin = NSPoint(x: caret.minX - 18, y: caret.maxY + 6)
            if origin.y + size.height > vf.maxY { origin.y = caret.minY - size.height - 6 }   // no room above: go below
            origin.x = min(max(origin.x, vf.minX + 8), vf.maxX - size.width - 8)
            origin.y = min(max(origin.y, vf.minY + 8), vf.maxY - size.height - 8)
            panel.setFrame(NSRect(origin: origin, size: size), display: true)
        } else {
            model.docked = true
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            let vf = screen?.visibleFrame ?? .zero
            panel.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 28, width: size.width, height: size.height), display: true)
        }
        _ = size
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }

    /// Keeps the capsule anchored while its width changes with the live words.
    func relayout() {
        guard panel.isVisible else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        var f = panel.frame
        guard abs(f.width - size.width) > 0.5 || abs(f.height - size.height) > 0.5 else { return }
        if model.docked { f.origin.x = f.midX - size.width / 2 }
        f.size = size
        panel.setFrame(f, display: true)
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
            return nil
        }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, range, &boundsRef) == .success,
              let b = boundsRef, CFGetTypeID(b) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(b, to: AXValue.self), .cgRect, &rect), rect.width >= 0,
              rect.height >= 6, rect.height <= 120, !(rect.origin.x == 0 && rect.origin.y == 0) else { return nil }
        let flipped = flip(rect)
        // Must land inside the focused app's window, or it's a bogus answer.
        guard NSScreen.screens.contains(where: { $0.frame.contains(flipped.origin) }) else { return nil }
        return flipped
    }

    /// AX uses top-left origin of the primary screen; AppKit uses bottom-left.
    private static func flip(_ r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

}
