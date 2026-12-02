import Foundation
import Synchronization

/// Marks the mouse and keyboard events Omi posts itself, so its own keys (an Esc in a menu, ⌘A) never trigger Omi's
/// shortcuts and never count as the owner touching the Mac. Set as `eventSourceUserData` on every synthetic event.
public enum OmiEventTag {
    public static let value: Int64 = 0x4F4D_4931   // "OMI1"
}

/// When the owner last touched the mouse or keyboard (fed by the event tap; Omi's own tagged events are ignored).
/// Omi's on-screen actions pause while the owner is using the Mac.
public enum OwnerInput {
    private static let lastNs = Atomic<UInt64>(0)

    public static func noteActivity(now: UInt64 = DispatchTime.now().uptimeNanoseconds) { lastNs.store(now, ordering: .relaxed) }

    /// Seconds since the owner's last input (infinity when never seen, e.g. no Input Monitoring permission).
    public static func secondsSinceActivity(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
        let last = lastNs.load(ordering: .relaxed)
        guard last > 0, now >= last else { return .infinity }
        return Double(now - last) / 1e9
    }

    /// Waits until the owner has been still for `quiet` seconds. False when they kept going past `maxWait`.
    public static func waitUntilIdle(quiet: Double = 0.8, maxWait: Duration = .seconds(12)) async -> Bool {
        let deadline = ContinuousClock.now + maxWait
        while secondsSinceActivity() < quiet {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}
