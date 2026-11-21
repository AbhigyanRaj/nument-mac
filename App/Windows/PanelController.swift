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
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            .padding(PanelController.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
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
    /// Bumps on every show/hide so a late hide or chip timeout never closes a newer panel.
    private var generation = 0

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
        if Self.demoBackdrop {
            // Mock screenshots: the panel inside a fake desktop so its glass blurs real content.
            let demo = NSHostingView(rootView: DemoBackdrop { PanelRoot(model: self.model, onHeight: { _ in }).padding(.trailing, -10).padding(.top, -22) })
            demo.autoresizingMask = [.width, .height]
            panel.contentView = demo
        }
    }

    static let demoBackdrop = ProcessInfo.processInfo.environment["OMI_DEMO_BACKDROP"] == "1"

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    /// Grows out of the menu-bar icon (SwiftUI springs the glass from the top-right corner).
    func show(focusTyping: Bool = false) {
        generation += 1
        model.chip = false
        reposition()
        if !panel.isVisible || !model.presented {
            // The app the owner is in leads the listening pill.
            if let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier != Bundle.main.bundleIdentifier {
                model.frontApp = app.bundleIdentifier
            }
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            DispatchQueue.main.async { [weak self] in self?.model.presented = true }
        }
        if focusTyping { panel.makeKey() }
    }

    /// Melts back into the icon.
    func hide() {
        guard panel.isVisible else { return }
        generation += 1
        let gen = generation
        model.presented = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen else { return }
                self.panel.orderOut(nil)
                self.model.dismissed()
            }
        }
    }

    /// End of a conversation: shrink to a live chip (song, task) for a few seconds, then melt back.
    /// Without anything live to show it just hides.
    func collapse(after seconds: Double = 4) {
        guard panel.isVisible else { return }
        let live: Bool = {
            if model.result?.chip != nil { return true }
            if case .done = model.state { return true }
            return false
        }()
        guard live else { hide(); return }
        generation += 1
        let gen = generation
        model.chip = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == gen, self.model.chip else { return }
                self.hide()
            }
        }
    }

    /// The panel's content changed height. Grow the window at once (SwiftUI animates the glass inside it);
    /// shrink it only after the animation settles so nothing is clipped mid-morph.
    private func contentChanged(_ height: CGFloat) {
        guard !Self.demoBackdrop, abs(height - contentHeight) > 0.5 else { return }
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
        if Self.demoBackdrop {
            let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
            panel.level = .normal
            panel.setFrame(NSRect(x: vf.midX - 480, y: vf.midY - 310, width: 960, height: 620), display: true)
            return
        }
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
