import AppKit
import OmiComputer

/// Omi's own on-screen cursor(s), Miro style: an indigo arrow with a name tag that glides to what Omi is about to
/// click or type into, ripples on a click, and fades out when the task ends. Click-through, on every Space, left out
/// of screenshots (so Omi's own screen reading never sees it), and never moves the owner's pointer.
@MainActor
final class OmiCursorOverlay {
    static let shared = OmiCursorOverlay()

    private var cursors: [String: CursorPanel] = [:]
    private var fadeTasks: [String: Task<Void, Never>] = [:]

    /// Glides cursor `id` to `point` (global, top-left origin) and shows the action. Returns when it has arrived.
    func show(_ action: CursorAction, at point: CGPoint, label: String, id: String) async {
        fadeTasks[id]?.cancel()
        let panel: CursorPanel
        var fresh = false
        if let p = cursors[id] { panel = p } else {
            panel = CursorPanel(tint: Self.tint(for: id))
            cursors[id] = panel
            fresh = true
        }
        panel.setLabel(Self.caption(action, label))
        let target = CursorPanel.origin(forTip: Self.appKitPoint(point))
        if fresh {
            panel.setFrameOrigin(target)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            await animate(0.12) { panel.animator().alphaValue = 1 }
        } else {
            panel.orderFrontRegardless()
            if panel.alphaValue < 1 { panel.animator().alphaValue = 1 }
            let from = panel.frame.origin
            let distance = hypot(target.x - from.x, target.y - from.y)
            let duration = min(0.28, max(0.12, distance / 2_400))
            await animate(duration) { panel.animator().setFrameOrigin(target) }
        }
        if action == .click { panel.ripple() }
    }

    /// Fades cursor `id` out shortly after its last action.
    func finish(id: String) {
        guard let panel = cursors[id] else { return }
        fadeTasks[id]?.cancel()
        fadeTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self else { return }
            await self.animate(0.25) { panel.animator().alphaValue = 0 }
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
            self.cursors[id] = nil
        }
    }

    private func animate(_ duration: TimeInterval, _ changes: @escaping () -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                changes()
            }, completionHandler: { cont.resume() })
        }
    }

    static func caption(_ action: CursorAction, _ label: String) -> String {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .type: return "Omi · typing"
        case .scroll: return "Omi · scrolling"
        default: return name.isEmpty || name == "Omi" ? "Omi" : "Omi · \(name)"
        }
    }

    /// Indigo for the main cursor; other executors get their own colour so parallel work is easy to follow.
    static func tint(for id: String) -> NSColor {
        let palette: [NSColor] = [
            NSColor(srgbRed: 0.31, green: 0.27, blue: 0.90, alpha: 1),   // indigo
            NSColor(srgbRed: 0.05, green: 0.58, blue: 0.53, alpha: 1),   // teal
            NSColor(srgbRed: 0.85, green: 0.35, blue: 0.10, alpha: 1),   // orange
        ]
        if id == "omi" { return palette[0] }
        return palette[1 + abs(id.hashValue) % (palette.count - 1)]
    }

    /// Global top-left point (CGEvent space) → AppKit screen point (bottom-left of the main display).
    static func appKitPoint(_ p: CGPoint) -> CGPoint {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x, y: mainHeight - p.y)
    }
}

/// One cursor: arrow + name tag in a small transparent panel. The arrow's tip sits at `tipOffset` from the
/// panel's top-left corner, with room around it for the click ripple.
final class CursorPanel: NSPanel {
    static let size = CGSize(width: 220, height: 84)
    static let tipOffset = CGPoint(x: 36, y: 30)   // from the top-left

    static func origin(forTip tip: CGPoint) -> CGPoint {
        CGPoint(x: tip.x - tipOffset.x, y: tip.y - (size.height - tipOffset.y))
    }

    private let view: CursorView

    init(tint: NSColor) {
        view = CursorView(frame: CGRect(origin: .zero, size: Self.size), tint: tint)
        super.init(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        sharingType = .none            // not in screenshots: Omi's own screen reading must not see it
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        contentView = view
        setAccessibilityElement(false)
        view.setAccessibilityElement(false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setLabel(_ text: String) { view.label = text }
    func ripple() { view.ripple() }
}

final class CursorView: NSView {
    var label = "Omi" { didSet { needsDisplay = true } }
    private let tint: NSColor

    init(frame: CGRect, tint: NSColor) {
        self.tint = tint
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let tip = CursorPanel.tipOffset
        // Arrow pointer, tip at `tip`.
        let arrow = NSBezierPath()
        let pts: [CGPoint] = [(0, 0), (0, 19), (4.6, 14.8), (8.2, 22.6), (11.4, 21.2), (7.9, 13.6), (14, 13.6)].map {
            CGPoint(x: tip.x + $0.0, y: tip.y + $0.1)
        }
        arrow.move(to: pts[0])
        for p in pts.dropFirst() { arrow.line(to: p) }
        arrow.close()
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = CGSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.set()
        tint.setFill()
        arrow.fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        NSColor.white.setStroke()
        arrow.lineWidth = 1.6
        arrow.stroke()

        // Name tag just below-right of the arrow.
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        let text = label as NSString
        let size = text.size(withAttributes: attrs)
        let maxWidth = bounds.width - tip.x - 18
        let pill = CGRect(x: tip.x + 12, y: tip.y + 20, width: min(size.width + 16, maxWidth), height: size.height + 7)
        let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        tint.setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        path.lineWidth = 1
        path.stroke()
        text.draw(with: CGRect(x: pill.minX + 8, y: pill.minY + 3.5, width: pill.width - 16, height: size.height),
                  options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attrs)
    }

    /// A soft ring that grows from the tip and fades: "clicked here".
    func ripple() {
        guard let layer else { return }
        let tip = CursorPanel.tipOffset
        let ring = CAShapeLayer()
        let r: CGFloat = 22
        // The layer is not flipped: convert the tip from the top-left.
        let center = CGPoint(x: tip.x, y: bounds.height - tip.y)
        ring.path = CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2), transform: nil)
        ring.fillColor = tint.withAlphaComponent(0.18).cgColor
        ring.strokeColor = tint.withAlphaComponent(0.85).cgColor
        ring.lineWidth = 2
        ring.frame = layer.bounds
        layer.addSublayer(ring)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.25
        scale.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.anchorPoint = CGPoint(x: center.x / layer.bounds.width, y: center.y / layer.bounds.height)
        ring.frame = layer.bounds
        ring.opacity = 0
        ring.add(group, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ring.removeFromSuperlayer() }
    }
}

/// The bridge the computer-use engine calls (any thread → main actor).
struct OmiCursorVisualizer: ActionVisualizer {
    func show(_ action: CursorAction, at point: CGPoint, label: String, cursor: String) async {
        await OmiCursorOverlay.shared.show(action, at: point, label: label, id: cursor)
    }

    func finish(cursor: String) async {
        await OmiCursorOverlay.shared.finish(id: cursor)
    }
}
