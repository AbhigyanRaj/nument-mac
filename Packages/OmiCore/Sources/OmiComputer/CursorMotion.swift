import CoreGraphics
import Foundation

// Pure cursor logic (no AppKit): easing curves, the per-frame spring, and the multi-cursor registry. Unit-tested.

/// Easing curves for Omi's cursor.
public enum CursorEasing {
    /// Cubic ease-in-out on 0...1.
    public static func cubicInOut(_ t: Double) -> Double {
        let t = min(1, max(0, t))
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    /// Exact critically damped spring: offset `y` from the target and velocity `v` after `t` seconds at stiffness `omega`.
    /// Never overshoots (from rest) and is stable for any step size, so a dropped frame never makes the cursor jump.
    public static func criticallyDamped(y: Double, v: Double, omega: Double, t: Double) -> (y: Double, v: Double) {
        let e = exp(-omega * t)
        let k = v + omega * y
        return ((y + k * t) * e, (v - omega * k * t) * e)
    }

    /// Time for a critically damped spring from rest to come within `fraction` of the distance (Newton on (1+wt)e^-wt).
    public static func settleTime(omega: Double, fraction: Double = 0.01) -> Double {
        var x = 6.0   // x = omega * t
        for _ in 0..<20 {
            let f = (1 + x) * exp(-x) - fraction
            let df = -x * exp(-x)
            x -= f / df
        }
        return x / omega
    }
}

/// One cursor's motion: a critically damped spring toward `target`, stepped once per display frame.
public struct CursorSpring: Sendable, Equatable {
    public var position: CGPoint
    public var velocity: CGVector = .zero
    public var target: CGPoint
    /// Stiffness: 30 settles a glide in about 0.22 s whatever the distance.
    public var omega: Double

    public init(at p: CGPoint, omega: Double = 30) {
        position = p
        target = p
        self.omega = omega
    }

    /// Advances `dt` seconds (clamped to 1/20 s so a stall never teleports the cursor).
    public mutating func step(_ dt: Double) {
        let dt = min(max(dt, 0), 1.0 / 20)
        let x = CursorEasing.criticallyDamped(y: position.x - target.x, v: velocity.dx, omega: omega, t: dt)
        let y = CursorEasing.criticallyDamped(y: position.y - target.y, v: velocity.dy, omega: omega, t: dt)
        position = CGPoint(x: target.x + x.y, y: target.y + y.y)
        velocity = CGVector(dx: x.v, dy: y.v)
        if isSettled { snap() }
    }

    public var distance: Double { hypot(position.x - target.x, position.y - target.y) }
    public var speed: Double { hypot(velocity.dx, velocity.dy) }
    /// Close enough to call it arrived (sub-pixel and slow).
    public var isSettled: Bool { distance < 0.5 && speed < 8 }
    /// Near enough to show the click (the last pixels finish under the ripple).
    public var hasArrived: Bool { distance < 3 }

    public mutating func snap() {
        position = target
        velocity = .zero
    }
}

/// One concurrent Omi cursor.
public struct CursorSession: Sendable, Equatable {
    public var id: String
    public var label: String
    /// Index into the overlay's palette: 0 is the main cursor's sky blue.
    public var colorIndex: Int
    public var lastPoint: CGPoint?
}

/// Which cursors exist, keyed by session / task id. Pure bookkeeping; the overlay draws what's here.
public struct CursorRegistry: Sendable, Equatable {
    /// The single-cursor API's session. "omi" (the old id) and "" mean the same cursor.
    public static let mainID = "main"
    public static let paletteCount = 6

    public static func normalize(_ id: String) -> String {
        let t = id.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t == "omi" ? mainID : t
    }

    public private(set) var sessions: [String: CursorSession] = [:]

    public init() {}

    public var ids: [String] { sessions.keys.sorted() }
    public subscript(id: String) -> CursorSession? { sessions[Self.normalize(id)] }

    /// Creates the session's cursor (or returns the existing one, relabelled when `label` is given).
    @discardableResult
    public mutating func create(_ id: String, label: String? = nil) -> CursorSession {
        let key = Self.normalize(id)
        if var s = sessions[key] {
            if let label, !label.isEmpty { s.label = label; sessions[key] = s }
            return s
        }
        let s = CursorSession(id: key, label: (label?.isEmpty == false ? label! : "Omi"), colorIndex: nextColor(for: key))
        sessions[key] = s
        return s
    }

    /// Records a move (creating the cursor if needed).
    @discardableResult
    public mutating func move(_ id: String, to p: CGPoint, label: String? = nil) -> CursorSession {
        var s = create(id, label: label)
        s.lastPoint = p
        sessions[s.id] = s
        return s
    }

    @discardableResult
    public mutating func remove(_ id: String) -> CursorSession? {
        sessions.removeValue(forKey: Self.normalize(id))
    }

    /// Main gets colour 0; every other session the lowest free colour 1..<paletteCount, cycling once all are taken.
    func nextColor(for key: String) -> Int {
        if key == Self.mainID { return 0 }
        let used = Set(sessions.values.map(\.colorIndex))
        if let free = (1..<Self.paletteCount).first(where: { !used.contains($0) }) { return free }
        let others = sessions.values.filter { $0.id != Self.mainID }.count
        return 1 + others % (Self.paletteCount - 1)
    }
}
