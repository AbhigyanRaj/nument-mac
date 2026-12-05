import CoreGraphics
import Foundation
import OmiFoundation

/// What the visible Omi cursor is doing.
public enum CursorAction: String, Sendable {
    case point, click, type, scroll, key
}

/// Draws Omi's own cursor(s) on screen (the app's overlay). The owner's pointer never moves for it: Omi's cursor glides
/// to the target, shows the click or typing, and the action runs through accessibility, the page, per-process events,
/// or (only when allowed) a click that returns the owner's pointer at once.
///
/// `cursor` is a session / task id: each id is its own cursor with its own colour, so parallel tasks in different
/// apps are easy to follow. "omi" (the single-cursor id) is the main session.
public protocol ActionVisualizer: Sendable {
    /// Glides cursor `cursor` to `point` (global, top-left origin) and shows `action`; returns once it has arrived.
    func show(_ action: CursorAction, at point: CGPoint, label: String, cursor: String) async
    /// The run is over: fade the cursor out.
    func finish(cursor: String) async
    /// Starts gliding toward a predicted target and returns at once (the next `show` lands sooner).
    func aim(at point: CGPoint, label: String, cursor: String) async
    /// Creates (or relabels) a session's cursor without moving it.
    func create(cursor: String, label: String) async
    /// A click ripple where the cursor is (or at `point`).
    func pulse(at point: CGPoint?, cursor: String) async
    /// Removes a session's cursor now.
    func remove(cursor: String) async
}

/// Defaults so older visualizers (only `show` / `finish`) keep working.
public extension ActionVisualizer {
    func aim(at point: CGPoint, label: String, cursor: String) async {}
    func create(cursor: String, label: String) async {}
    func pulse(at point: CGPoint?, cursor: String) async {
        if let point { await show(.click, at: point, label: "Omi", cursor: cursor) }
    }
    func remove(cursor: String) async { await finish(cursor: cursor) }
}

/// The installed visualizer (none in tests and CLIs), and the multi-cursor API.
public enum OmiCursor {
    /// The single-cursor session id (the registry treats it as `CursorRegistry.mainID`).
    public static let main = "omi"

    private static let current = Mutex<(any ActionVisualizer)?>(nil)

    public static func install(_ visualizer: (any ActionVisualizer)?) { current.withLock { $0 = visualizer } }

    /// Installs OmiComputer's own overlay (spring-animated, multi-cursor) as the visualizer.
    public static func installOverlay() { install(OverlayCursorVisualizer()) }

    private static var visualizer: (any ActionVisualizer)? { current.withLock { $0 } }

    // Single-cursor API (unchanged).

    static func show(_ action: CursorAction, at point: CGPoint?, label: String = "Omi", cursor: String = main) async {
        guard let point, let v = visualizer else { return }
        await v.show(action, at: point, label: label, cursor: cursor)
    }

    static func finish(cursor: String = main) async {
        guard let v = visualizer else { return }
        await v.finish(cursor: cursor)
    }

    // Registry API: one cursor per session / task id.

    /// Creates (or relabels) `session`'s cursor; it appears on its first move.
    public static func create(session: String, label: String) async {
        await visualizer?.create(cursor: session, label: label)
    }

    /// Glides `session`'s cursor to `point` and returns once it has arrived.
    public static func move(session: String, to point: CGPoint, label: String = "Omi", action: CursorAction = .point) async {
        await visualizer?.show(action, at: point, label: label, cursor: session)
    }

    /// Starts `session`'s cursor gliding toward `point` and returns immediately (call as soon as a target is known).
    public static func aim(session: String = main, at point: CGPoint?, label: String = "Omi") async {
        guard let point else { return }
        await visualizer?.aim(at: point, label: label, cursor: session)
    }

    /// A click ripple on `session`'s cursor (at `point` if given).
    public static func clickPulse(session: String, at point: CGPoint? = nil) async {
        await visualizer?.pulse(at: point, cursor: session)
    }

    /// Fades `session`'s cursor out after a short beat (the task ended).
    public static func finish(session: String) async { await finish(cursor: session) }

    /// Removes `session`'s cursor now.
    public static func remove(session: String) async {
        await visualizer?.remove(cursor: session)
    }
}
