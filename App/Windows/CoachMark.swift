import AppKit
import OmiFoundation
import OmiUI
import SwiftUI

/// After setup: a dark coach mark hanging under Omi's menu-bar icon ("Tap ⌥ or say Hey Omi"), shown once.
@MainActor
enum CoachMark {
    private static let shownKey = "coach.menuBar.shown"
    private static var panel: NSPanel?

    static func showOnce(under button: NSStatusBarButton?) {
        guard !OmiIdentifiers.defaults.bool(forKey: shownKey) else { return }
        OmiIdentifiers.defaults.set(true, forKey: shownKey)
        // Let the setup window fade first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { show(under: button) }
    }

    static func show(under button: NSStatusBarButton?) {
        dismiss()
        let size = CGSize(width: 340, height: 196)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: CoachMarkView(dismiss: { dismiss() }))
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host
        // Under the icon, the arrow pointing at it; kept on screen.
        var anchor = CGPoint(x: (NSScreen.main?.frame.maxX ?? 1200) - 200, y: (NSScreen.main?.visibleFrame.maxY ?? 800))
        if let b = button, let w = b.window {
            let r = w.convertToScreen(b.convert(b.bounds, to: nil))
            anchor = CGPoint(x: r.midX, y: r.minY)
        }
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        var x = anchor.x - size.width / 2
        if let f = screen?.visibleFrame { x = min(max(x, f.minX + 8), f.maxX - size.width - 8) }
        p.setFrameOrigin(CGPoint(x: x, y: anchor.y - size.height - 4))
        host.rootView = CoachMarkView(arrowX: anchor.x - x, dismiss: { dismiss() })
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.3; p.animator().alphaValue = 1 }
        panel = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { if panel === p { dismiss() } }
    }

    static func dismiss() {
        guard let p = panel else { return }
        panel = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 }, completionHandler: {
            MainActor.assumeIsolated { p.orderOut(nil) }
        })
    }
}

private struct CoachMarkView: View {
    var arrowX: CGFloat = 170
    let dismiss: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            Triangle()
                .fill(Color(hex: 0x1E1E24))
                .frame(width: 22, height: 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(x: arrowX - 11)
            VStack(alignment: .leading, spacing: 8) {
                Text("Tap \u{2325} or say \u{201C}Hey Omi\u{201D}")
                    .font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
                Text("Omi lives up here. Ask for anything, in any app.")
                    .font(.system(size: 14)).foregroundStyle(.white.opacity(0.66))
                Button(action: dismiss) {
                    Text("Got it").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(hex: 0x111114))
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(LinearGradient(colors: [.white, Color(hex: 0xECECF1)], startPoint: .top, endPoint: .bottom),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 10)
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 20)
            .background(Color(hex: 0x1E1E24), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
        }
        .padding(.horizontal, 8).padding(.bottom, 14)
        .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
        .environment(\.colorScheme, .dark)
    }
}

private struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
