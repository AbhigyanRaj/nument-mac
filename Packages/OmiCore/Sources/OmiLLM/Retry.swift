import Foundation
import OmiFoundation

/// Jittered backoff that honours `Retry-After` (Step 11.5). The gateway is shared: never hammer.
public struct RetryPolicy: Sendable, Equatable {
    /// Base delay per retry (the last value repeats).
    public var backoff: [Duration]
    public var maxRetries: Int
    /// ± fraction applied to the base delay (0.2 → 80–120 %).
    public var jitter: Double
    /// A longer `Retry-After` than this skips straight to the fallback provider.
    public var maxRetryAfter: Duration

    public init(backoff: [Duration], maxRetries: Int, jitter: Double = 0.2, maxRetryAfter: Duration) {
        self.backoff = backoff
        self.maxRetries = maxRetries
        self.jitter = jitter
        self.maxRetryAfter = maxRetryAfter
    }

    /// Interactive jobs: 250 ms, 1 s; at most 2 retries; Retry-After up to 3 s.
    public static let interactive = RetryPolicy(
        backoff: [.milliseconds(250), .seconds(1)], maxRetries: 2, maxRetryAfter: .seconds(3))
    /// Background jobs (summaries, memory extraction) can wait longer.
    public static let background = RetryPolicy(
        backoff: [.seconds(1), .seconds(4), .seconds(10)], maxRetries: 3, maxRetryAfter: .seconds(30))
    public static let none = RetryPolicy(backoff: [], maxRetries: 0, maxRetryAfter: .zero)

    /// Delay before retry number `retry` (0-based), or nil when no retry should happen.
    /// `random` is a uniform value in 0..<1 (injected for tests).
    public func delay(forRetry retry: Int, retryAfter: Duration?, random: Double) -> Duration? {
        guard retry < maxRetries, !backoff.isEmpty else { return nil }
        if let retryAfter, retryAfter > maxRetryAfter { return nil }
        let base = backoff[min(retry, backoff.count - 1)]
        let factor = 1 - jitter + 2 * jitter * min(max(random, 0), 1)
        let jittered = Duration.milliseconds(Int64((Double(base.milliseconds) * factor).rounded()))
        if let retryAfter, retryAfter > jittered { return retryAfter }
        return jittered
    }
}
