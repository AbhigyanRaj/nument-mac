import AppKit
import OmiFoundation
import OmiUI
import SwiftUI

/// After setup: a dark coach mark hanging under the menu-bar icon ("Tap ⌥ or say Hey Omi"), shown once.
@MainActor
enum CoachMark {
    private static let shownKey = "coach.menuBar.shown"
    private static var panel: NSPanel?

    static func showOnce(under button: NSStatusBarButton?, assistant: String = "Omi") {
        guard !OmiIdentifiers.defaults.bool(forKey: shownKey) else { return }
        OmiIdentifiers.defaults.set(true, forKey: shownKey)
        // Let the setup window fade first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { show(under: button, assistant: assistant) }
    }

    static func show(under button: NSStatusBarButton?, assistant: String = "Omi") {
        dismiss()
        let size = CGSize(width: 260, height: 132)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: CoachMarkView(assistant: assistant, dismiss: { dismiss() }))
        host.frame = NSRect(origin: .zero, size: size)
        p.contentView = host
        // Under the icon, the arrow pointing at it; always below the menu bar and on screen.
        var buttonRect: CGRect?
        var screen = NSScreen.main
        if let b = button, let w = b.window {
            let r = w.convertToScreen(b.convert(b.bounds, to: nil))
            if r.width > 0, r.height > 0 {
                buttonRect = r
                screen = w.screen ?? NSScreen.screens.first { $0.frame.intersects(r) } ?? screen
            }
        }
        // The menu bar's real height (taller on notched screens); counted even when it auto-hides.
        let barHeight = max(NSStatusBar.system.thickness, screen?.safeAreaInsets.top ?? 0, 24)
        let place = CoachMarkPlacement.place(buttonRect: buttonRect, screen: screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900),
                              visible: screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875),
                              menuBarHeight: barHeight, size: size)
        let anchor = place.anchor
        let x = place.origin.x
        p.setFrameOrigin(place.origin)
        host.rootView = CoachMarkView(arrowX: anchor.x - x, assistant: assistant, dismiss: { dismiss() })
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
    var arrowX: CGFloat = 130
    var assistant = "Omi"
    let dismiss: () -> Void
    @State private var hover = false
    var body: some View {
        VStack(spacing: 0) {
            Triangle()
                .fill(Color(hex: 0x111114))
                .frame(width: 14, height: 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(x: min(max(arrowX - 15 - 7, 10), 230 - 24))
            VStack(alignment: .leading, spacing: 0) {
                Text("Tap \u{2325} or say \u{201C}Hey \(assistant)\u{201D}")
                    .font(Paper.ui(13, .semibold)).foregroundStyle(.white)
                Text("I live up here.")
                    .font(Paper.ui(11.5)).foregroundStyle(.white.opacity(0.65)).padding(.top, 3)
                Button(action: dismiss) {
                    Text("Got it").font(Paper.ui(12, .medium)).foregroundStyle(Color(hex: 0x111114))
                        .padding(.horizontal, 11).frame(height: 24)
                        .background(Color.white.opacity(hover ? 0.9 : 1), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(PressStyle())
                .onHover { hover = $0 }
                .keyboardShortcut(.defaultAction)
                .padding(.top, 10)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(width: 230, alignment: .leading)
            .background(Color(hex: 0x111114), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
        }
        .frame(width: 230)
        .padding(.horizontal, 15).padding(.bottom, 24)
        .frame(maxHeight: .infinity, alignment: .top)
        .shadow(color: .black.opacity(0.35), radius: 15, y: 10)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tap Option or say Hey \(assistant). \(assistant) lives in the menu bar.")
    }
}

/// Press: scale 0.975 (80 ms in, 400 ms out).
private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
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
