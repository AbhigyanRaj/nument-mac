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

/// Hosts the panel with a transparent margin for its shadow and reports the panel's height so the window can
/// follow it (top edge pinned under the menu bar).
private struct PanelRoot: View {
    let model: PanelModel
    let onHeight: (CGFloat) -> Void
    var body: some View {
        PanelView(model: model)
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            .padding(PanelController.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

@MainActor
final class PanelController {
    let model = PanelModel()
    private let panel = OmiPanel()
    private weak var statusButton: NSStatusBarButton?
    /// Transparent margin around the visible panel (room for the SwiftUI shadow).
    static let margin: CGFloat = 28
    private var contentHeight: CGFloat = 120
    private var shrink: DispatchWorkItem?

    init(statusButton: NSStatusBarButton?) {
        self.statusButton = statusButton
        panel.hasShadow = false
        var root = PanelRoot(model: model, onHeight: { _ in })
        let host = NSHostingView(rootView: root)
        root = PanelRoot(model: model, onHeight: { [weak self] h in self?.contentChanged(h) })
        host.rootView = root
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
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

    /// The panel's content changed height. Grow the window at once (SwiftUI animates the glass inside it);
    /// shrink it only after the animation settles so nothing is clipped mid-morph.
    private func contentChanged(_ height: CGFloat) {
        guard abs(height - contentHeight) > 0.5 else { return }
        contentHeight = height
        let current = panel.frame.height - Self.margin * 2
        shrink?.cancel()
        if height >= current {
            place(height: height)
        } else {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self.map { $0.place(height: $0.contentHeight) } }
            }
            shrink = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
    }

    /// Re-anchors the panel under the menu-bar icon's screen (top-right corner).
    func reposition() { place(height: max(contentHeight, panel.frame.height - Self.margin * 2)) }

    private func place(height: CGFloat) {
        let screen = statusButton?.window?.screen ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let vf = screen.visibleFrame
        let w = PanelView.width + Self.margin * 2
        let h = height + Self.margin * 2
        let x = vf.maxX - w + Self.margin - 10          // visible panel 10 pt from the right edge
        let y = vf.maxY - h + Self.margin - 6           // 6 pt below the menu bar
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }
}
