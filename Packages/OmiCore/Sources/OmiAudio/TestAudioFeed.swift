import Foundation

/// Test hook: replaces the microphone's samples with a queued clip, in real time (the mic callbacks set the pace),
/// so recognition, endpointing and speed can be measured exactly as if the owner spoke. While a test feed is armed the
/// real mic is replaced by silence. Only active when `OMI_LISTEN_AUDIO` is set; otherwise one cheap check per callback.
public final class TestAudioFeed: @unchecked Sendable {
    public static let shared = TestAudioFeed()
    public static let enabled = ProcessInfo.processInfo.environment["OMI_LISTEN_AUDIO"] != nil
        || ProcessInfo.processInfo.environment["OMI_BARGE_AUDIO"] != nil

    private let lock = NSLock()
    private var queue: [Float] = []
    private var cursor = 0
    private var armed = false

    /// Starts replacing the mic: silence until `enqueue`, then the clip, then silence.
    public func arm() { lock.lock(); armed = true; lock.unlock() }
    public func enqueue(_ samples: [Float]) { lock.lock(); queue.append(contentsOf: samples); lock.unlock() }

    /// Substitutes `count` samples (the clip, or silence) when armed; nil = use the mic.
    func take(_ count: Int) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        guard armed else { return nil }
        var out = [Float](repeating: 0, count: count)
        let n = min(count, queue.count - cursor)
        if n > 0 { for i in 0..<n { out[i] = queue[cursor + i] }; cursor += n }
        return out
    }
}
