import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// OmiComputer's own cursor overlay: any number of cursors (one per session id), each a small click-through panel
/// with an arrow and a name tag in its own colour. Motion is a critically damped spring stepped on the display's
/// refresh (CADisplayLink), so glides are smooth at 60/120 Hz and retargeting mid-glide keeps momentum.
/// Never moves the owner's pointer; left out of screenshots.
@MainActor
public final class CursorOverlay: NSObject {
    public static let shared = CursorOverlay()

    private var registry = CursorRegistry()
    private var panels: [String: OverlayCursorPanel] = [:]
    private var springs: [String: CursorSpring] = [:]
    private var arrivals: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var fadeTasks: [String: Task<Void, Never>] = [:]
    private var link: CADisplayLink?
    private var timer: Timer?
    private var lastTick: CFTimeInterval = 0

    /// Longest `show` waits for the glide before showing the action anyway.
    public var maxArrivalWait: Duration = .milliseconds(260)

    public var sessionIDs: [String] { registry.ids }

    // MARK: Registry API

    public func create(_ id: String, label: String) {
        let s = registry.create(id, label: label)
        panels[s.id]?.setLabel(Self.caption(.point, label: "", session: s.label))
    }

    /// Starts the cursor gliding to `point` (global, top-left) and returns at once.
    public func aim(_ id: String, at point: CGPoint, label: String? = nil, action: CursorAction = .point, detail: String = "") {
        let s = registry.move(id, to: point, label: label)
        fadeTasks[s.id]?.cancel()
        fadeTasks[s.id] = nil
        let tip = Self.appKitPoint(point)
        let panel: OverlayCursorPanel
        if let p = panels[s.id] {
            panel = p
            if panel.alphaValue < 1 { panel.animator().alphaValue = 1 }
            panel.orderFrontRegardless()
        } else {
            panel = OverlayCursorPanel(tint: Self.tint(s.colorIndex))
            panels[s.id] = panel
            // Enter from the owner's pointer when it's near (reading it never moves it), else just short of the target.
            let pointer = Self.appKitPoint(CGEvent(source: nil)?.location ?? point)
            let start = hypot(pointer.x - tip.x, pointer.y - tip.y) < 700 ? pointer : CGPoint(x: tip.x - 28, y: tip.y + 28)
            springs[s.id] = CursorSpring(at: start)
            panel.setFrameOrigin(OverlayCursorPanel.origin(forTip: start))
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }
        panel.setLabel(Self.caption(action, label: detail, session: s.label))
        springs[s.id, default: CursorSpring(at: tip)].target = tip
        startTicking()
    }

    /// Glides to `point`, waits until it has (nearly) arrived, then shows the action (a ripple for clicks).
    public func show(_ action: CursorAction, at point: CGPoint, label: String, id: String) async {
        let key = CursorRegistry.normalize(id)
        let detail = label == "Omi" ? "" : label
        aim(key, at: point, label: nil, action: action, detail: detail)
        if !(springs[key]?.hasArrived ?? true) { await waitForArrival(key) }
        if action == .click { panels[key]?.ripple() }
    }

    public func pulse(_ id: String, at point: CGPoint?) async {
        let key = CursorRegistry.normalize(id)
        if let point {
            await show(.click, at: point, label: "Omi", id: key)
        } else {
            panels[key]?.ripple()
        }
    }

    /// Fades the cursor out shortly after its last action.
    public func finish(_ id: String, after delay: Duration = .milliseconds(900)) {
        let key = CursorRegistry.normalize(id)
        guard let panel = panels[key] else { registry.remove(key); return }
        fadeTasks[key]?.cancel()
        fadeTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    panel.animator().alphaValue = 0
                }, completionHandler: { cont.resume() })
            }
            guard !Task.isCancelled else { return }
            self.drop(key)
        }
    }

    /// Removes the cursor now.
    public func remove(_ id: String) { finish(id, after: .zero) }

    private func drop(_ key: String) {
        panels[key]?.orderOut(nil)
        panels[key] = nil
        springs[key] = nil
        registry.remove(key)
        fadeTasks[key] = nil
        resumeArrivals(key)
    }

    // MARK: Frame loop

    private func startTicking() {
        if let link { link.isPaused = false; return }
        if timer != nil { return }
        lastTick = CACurrentMediaTime()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let l = screen.displayLink(target: self, selector: #selector(onDisplayLink(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        } else {
            let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.advance(now: CACurrentMediaTime()) }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    @objc private func onDisplayLink(_ l: CADisplayLink) { advance(now: l.timestamp) }

    private func advance(now: CFTimeInterval) {
        var dt = now - lastTick
        if dt <= 0 || dt > 0.25 { dt = 1.0 / 60 }   // first frame after a pause
        lastTick = now
        var moving = false
        for (key, var spring) in springs {
            spring.step(dt)
            springs[key] = spring
            panels[key]?.setFrameOrigin(OverlayCursorPanel.origin(forTip: spring.position))
            if spring.hasArrived { resumeArrivals(key) }
            if !spring.isSettled { moving = true }
        }
        if !moving {
            link?.isPaused = true
            timer?.invalidate()
            timer = nil
        }
    }

    private func waitForArrival(_ key: String) async {
        let token = UUID()
        let wait = maxArrivalWait
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.resume(key, token)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            arrivals[key, default: [:]][token] = cont
        }
        timeout.cancel()
    }

    private func resume(_ key: String, _ token: UUID) {
        arrivals[key]?.removeValue(forKey: token)?.resume()
    }

    private func resumeArrivals(_ key: String) {
        guard let waiting = arrivals.removeValue(forKey: key) else { return }
        for c in waiting.values { c.resume() }
    }

    // MARK: Look

    static func caption(_ action: CursorAction, label: String, session: String) -> String {
        let who = session.isEmpty || session == "Omi" ? "Omi" : session
        let what = label.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case .type: return "\(who) · typing"
        case .scroll: return "\(who) · scrolling"
        default: return what.isEmpty ? who : "\(who) · \(what.prefix(28))"
        }
    }

    /// Same palette as the app's cursor: sky for main, then pastels per parallel session.
    static func tint(_ index: Int) -> NSColor {
        let palette: [NSColor] = [
            NSColor(srgbRed: 0.47, green: 0.76, blue: 0.96, alpha: 1),   // sky
            NSColor(srgbRed: 0.98, green: 0.85, blue: 0.40, alpha: 1),   // butter
            NSColor(srgbRed: 0.45, green: 0.78, blue: 0.50, alpha: 1),   // mint
            NSColor(srgbRed: 0.96, green: 0.74, blue: 0.74, alpha: 1),   // blush
            NSColor(srgbRed: 0.27, green: 0.36, blue: 0.95, alpha: 1),   // blue
            NSColor(srgbRed: 0.93, green: 0.45, blue: 0.50, alpha: 1),   // coral
        ]
        return palette[((index % palette.count) + palette.count) % palette.count]
    }

    static func ink(on tint: NSColor) -> NSColor {
        let c = tint.usingColorSpace(.sRGB) ?? tint
        let luma = 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
        return luma > 0.6 ? c.blended(withFraction: 0.78, of: .black) ?? .black : .white
    }

    /// Global top-left point (CGEvent space) to AppKit screen point (bottom-left of the main display).
    static func appKitPoint(_ p: CGPoint) -> CGPoint {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x, y: mainHeight - p.y)
    }
}

/// The bridge the engine calls from any thread: `OmiCursor.installOverlay()` installs it.
public struct OverlayCursorVisualizer: ActionVisualizer {
    public init() {}
    public func show(_ action: CursorAction, at point: CGPoint, label: String, cursor: String) async {
        await CursorOverlay.shared.show(action, at: point, label: label, id: cursor)
    }
    public func finish(cursor: String) async { await CursorOverlay.shared.finish(cursor) }
    public func aim(at point: CGPoint, label: String, cursor: String) async {
        await CursorOverlay.shared.aim(cursor, at: point, detail: label == "Omi" ? "" : label)
    }
    public func create(cursor: String, label: String) async { await CursorOverlay.shared.create(cursor, label: label) }
    public func pulse(at point: CGPoint?, cursor: String) async { await CursorOverlay.shared.pulse(cursor, at: point) }
    public func remove(cursor: String) async { await CursorOverlay.shared.remove(cursor) }
}

/// One cursor: arrow + name tag in a small transparent panel; the tip sits at `tipOffset` from the top-left.
final class OverlayCursorPanel: NSPanel {
    static let size = CGSize(width: 240, height: 84)
    static let tipOffset = CGPoint(x: 36, y: 30)

    static func origin(forTip tip: CGPoint) -> CGPoint {
        CGPoint(x: (tip.x - tipOffset.x).rounded(), y: (tip.y - (size.height - tipOffset.y)).rounded())
    }

    private let view: OverlayCursorView

    init(tint: NSColor) {
        view = OverlayCursorView(frame: CGRect(origin: .zero, size: Self.size), tint: tint)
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
        animationBehavior = .none
        contentView = view
        setAccessibilityElement(false)
        view.setAccessibilityElement(false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setLabel(_ text: String) { if view.label != text { view.label = text } }
    func ripple() { view.ripple() }
}

final class OverlayCursorView: NSView {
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
        let tip = OverlayCursorPanel.tipOffset
        NSGraphicsContext.current?.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = CGSize(width: 0, height: -0.5)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.16)
        shadow.set()
        tint.setFill()
        let arrow = NSBezierPath()
        let pts: [CGPoint] = [(0, 0), (15, 6), (7.5, 7.5), (6, 15)].map { CGPoint(x: tip.x + $0.0, y: tip.y + $0.1) }
        arrow.move(to: pts[0])
        for p in pts.dropFirst() { arrow.line(to: p) }
        arrow.close()
        arrow.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                                                    .foregroundColor: CursorOverlay.ink(on: tint)]
        let text = label as NSString
        let size = text.size(withAttributes: attrs)
        let maxWidth = bounds.width - tip.x - 14
        let pill = CGRect(x: tip.x + 8, y: tip.y + 16, width: min(size.width + 20, maxWidth), height: size.height + 8)
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        NSGraphicsContext.current?.restoreGraphicsState()
        text.draw(with: CGRect(x: pill.minX + 10, y: pill.minY + 4, width: pill.width - 20, height: size.height),
                  options: [.truncatesLastVisibleLine, .usesLineFragmentOrigin], attributes: attrs)
    }

    /// A soft ring that grows from the tip and fades: "clicked here".
    func ripple() {
        guard let layer else { return }
        let tip = OverlayCursorPanel.tipOffset
        let ring = CAShapeLayer()
        let r: CGFloat = 22
        let center = CGPoint(x: tip.x, y: bounds.height - tip.y)   // layer space is not flipped
        ring.path = CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2), transform: nil)
        ring.fillColor = tint.withAlphaComponent(0.18).cgColor
        ring.strokeColor = tint.withAlphaComponent(0.85).cgColor
        ring.lineWidth = 2
        ring.anchorPoint = CGPoint(x: center.x / layer.bounds.width, y: center.y / layer.bounds.height)
        ring.frame = layer.bounds
        ring.opacity = 0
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
        ring.add(group, forKey: "ripple")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            ring.removeFromSuperlayer()
        }
    }
}
