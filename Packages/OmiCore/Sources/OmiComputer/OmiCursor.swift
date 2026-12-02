import CoreGraphics
import Foundation
import Synchronization

/// What the visible Omi cursor is doing.
public enum CursorAction: String, Sendable {
    case point, click, type, scroll, key
}

/// Draws Omi's own cursor on screen (the app's overlay). The owner's pointer never moves for it: Omi's cursor glides to
/// the target, shows the click or typing, and the action runs through accessibility, the page, or a click that
/// returns the owner's pointer at once.
public protocol ActionVisualizer: Sendable {
    /// Glides cursor `cursor` to `point` (global, top-left origin) and shows `action`; returns once it has arrived.
    func show(_ action: CursorAction, at point: CGPoint, label: String, cursor: String) async
    /// The run is over: fade the cursor out.
    func finish(cursor: String) async
}

/// The installed visualizer (none in tests and CLIs).
public enum OmiCursor {
    private static let current = Mutex<(any ActionVisualizer)?>(nil)

    public static func install(_ visualizer: (any ActionVisualizer)?) { current.withLock { $0 = visualizer } }

    static func show(_ action: CursorAction, at point: CGPoint?, label: String = "Omi", cursor: String = "omi") async {
        guard let point, let v = current.withLock({ $0 }) else { return }
        await v.show(action, at: point, label: label, cursor: cursor)
    }

    static func finish(cursor: String = "omi") async {
        guard let v = current.withLock({ $0 }) else { return }
        await v.finish(cursor: cursor)
    }
}
