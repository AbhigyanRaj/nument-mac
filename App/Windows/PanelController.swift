import AppKit
import OmiUI
import SwiftUI

/// Non-activating panel that drops from the top-right menu-bar icon (implementation.md Step 4.4).
final class OmiPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovable = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelController {
    let model = PanelModel()
    private let panel = OmiPanel()
    private weak var statusButton: NSStatusBarButton?
    private var hosting: NSHostingView<PanelView>?
    /// Transparent margin around the visible panel (room for the SwiftUI shadow).
    private let inset: CGFloat = 0

    init(statusButton: NSStatusBarButton?) {
        self.statusButton = statusButton
        let host = NSHostingView(rootView: PanelView(model: model))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        hosting = host
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    func show(focusTyping: Bool = false) {
        reposition()
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        if focusTyping { panel.makeKey() }
    }

    func hide() {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in
            MainActor.assumeIsolated { panel.orderOut(nil) }
        })
    }

    /// Re-measure after state changes (content height varies by state).
    func reposition() {
        guard let host = hosting else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let screen = statusButton?.window?.screen ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let vf = screen.visibleFrame
        let x = vf.maxX - size.width + inset - 12          // 12 pt from the right edge (visible panel)
        let y = vf.maxY - size.height + inset - 8           // 8 pt below the menu bar
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        panel.invalidateShadow()
    }
}
