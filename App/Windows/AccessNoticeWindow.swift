import AppKit
import OmiUI
import SwiftUI

/// "Your access to Nument has ended." / "Can't reach Nument": a small Paper window shown while features are paused.
@MainActor
final class AccessNoticeWindow {
    let model = AccessNoticeModel()
    private var window: NSWindow?

    func show(_ kind: AccessNoticeModel.Kind) {
        model.kind = kind
        model.checking = false
        if window == nil {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: AccessEndedView.size),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .aqua)
            w.contentView = NSHostingView(rootView: AccessEndedView(model: model))
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func hide() { window?.orderOut(nil) }
    var isVisible: Bool { window?.isVisible == true }
}
