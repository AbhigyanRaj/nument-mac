import Foundation

/// Normalized keyboard/mouse event fed to the recognizer (pure, testable; no CoreGraphics types).
public struct InputEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Modifier state changed. `key` is the modifier that changed; `isDown` its new state;
        /// `otherModifiersDown` = any modifier other than the gesture key is held.
        case modifier(key: ModifierKey, isDown: Bool, otherModifiersDown: Bool)
        case keyDown
        case mouseDown
        case scroll
    }
    public let kind: Kind
    /// Monotonic milliseconds.
    public let timeMs: Int64
    public init(_ kind: Kind, at timeMs: Int64) { self.kind = kind; self.timeMs = timeMs }
}

public enum ModifierKey: String, Sendable, CaseIterable, Codable {
    case control, option, rightOption, rightCommand, function, other
}

public enum Gesture: Sendable, Equatable {
    /// First valid tap released: start buffering audio now, nothing visible yet.
    case tapStarted
    /// Double-tap window passed without a second tap → Omi.
    case singleTap
    /// Second tap within the window → dictation.
    case doubleTap
}

/// Detects tap / double-tap of a single modifier key without interfering with shortcuts (⌃C, ⌃-click…).
/// Rules: implementation.md Step 5.2.
public struct GestureRecognizer: Sendable {
    public var key: ModifierKey
    public var tapMaxHoldMs: Int64
    public var doubleTapWindowMs: Int64
    /// If true, emit `.singleTap` immediately on release (no double-tap; dictation uses another shortcut).
    public var fasterSingleTap: Bool

    private enum State: Sendable, Equatable {
        case idle
        case down(at: Int64, tapsSoFar: Int, firstTapAt: Int64?)
        case waitingSecond(firstTapAt: Int64)
        case cooldown(until: Int64)        // after a double tap, ignore a third tap
        case spoiled                       // key still down but used as a modifier
    }
    private var state: State = .idle

    public init(key: ModifierKey = .control, tapMaxHoldMs: Int64 = 300, doubleTapWindowMs: Int64 = 250, fasterSingleTap: Bool = false) {
        self.key = key
        self.tapMaxHoldMs = tapMaxHoldMs
        self.doubleTapWindowMs = doubleTapWindowMs
        self.fasterSingleTap = fasterSingleTap
    }

    /// When the recognizer is waiting for a possible second tap, call `tick(now:)` at this time.
    public var pendingDeadline: Int64? {
        if case .waitingSecond(let t) = state { return t + doubleTapWindowMs }
        return nil
    }

    public mutating func handle(_ e: InputEvent) -> [Gesture] {
        var out = tick(now: e.timeMs)
        switch e.kind {
        case .modifier(let k, let isDown, let others) where k == key:
            if isDown {
                if others { state = .spoiled; break }
                switch state {
                case .waitingSecond(let first): state = .down(at: e.timeMs, tapsSoFar: 1, firstTapAt: first)
                case .cooldown(let until) where e.timeMs < until: state = .spoiled
                default: state = .down(at: e.timeMs, tapsSoFar: 0, firstTapAt: nil)
                }
            } else {
                guard case .down(let at, let taps, let first) = state else { state = .idle; break }
                if e.timeMs - at > tapMaxHoldMs { state = .idle; break }
                if taps == 0 {
                    if fasterSingleTap { out.append(.singleTap); state = .idle }
                    else { out.append(.tapStarted); state = .waitingSecond(firstTapAt: e.timeMs) }
                } else if let first, e.timeMs - first <= doubleTapWindowMs + tapMaxHoldMs {
                    out.append(.doubleTap); state = .cooldown(until: e.timeMs + doubleTapWindowMs)
                } else {
                    state = .idle
                }
            }
        case .modifier(_, let isDown, _):
            // Another modifier pressed while ours is down → it's a chord, not a tap.
            if isDown, case .down = state { state = .spoiled }
        case .keyDown, .mouseDown, .scroll:
            if case .down = state { state = .spoiled }
            if case .spoiled = state { break }
        }
        if case .spoiled = state, case .modifier(let k, false, _) = e.kind, k == key { state = .idle }
        return out
    }

    /// Advances time; emits `.singleTap` when the double-tap window expires.
    public mutating func tick(now: Int64) -> [Gesture] {
        switch state {
        case .waitingSecond(let first) where now - first > doubleTapWindowMs:
            state = .idle
            return [.singleTap]
        case .cooldown(let until) where now >= until:
            state = .idle
        default: break
        }
        return []
    }
}
