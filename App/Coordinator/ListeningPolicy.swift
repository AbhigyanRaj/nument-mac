import AppKit
import CoreGraphics
import OmiFoundation

/// Smart listening (Phase 0): macOS shows the orange mic icon whenever the mic is open, and apps can't hide it.
/// So the mic stays open for the wake word only while the owner is at the Mac. The Omi key always works.
@MainActor
final class ListeningPolicy {
    var mode: () -> ListeningMode = { .smart }
    var inCall: () -> Bool = { false }
    /// "Pause listening" from the menu.
    var pausedUntil: Date?
    static let idleLimit: TimeInterval = 300

    enum Reason: String { case listening, keyOnly, paused, locked, idle, call, lowPower }

    func decide() -> Reason {
        switch mode() {
        case .keyOnly: return .keyOnly
        case .always: return pausedUntil.map { $0 > Date() } == true ? .paused : .listening
        case .smart: break
        }
        if let until = pausedUntil, until > Date() { return .paused }
        if Self.screenLocked() { return .locked }
        if Self.idleSeconds() > Self.idleLimit { return .idle }
        if inCall() { return .call }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return .lowPower }
        return .listening
    }

    static func idleSeconds() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static func screenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true || (dict["CGSSessionScreenIsLocked"] as? Int) == 1
    }
}
